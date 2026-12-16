import ApxelKit
import Foundation
import SwiftUI
import os

#if APXEL_ENGINE
/// The bridge asks its caller for this process's footprint while it runs, so
/// its report can say what the charge was at each step. A C callback carries
/// no context, which is why this is a function of the file and not a closure,
/// and it reads the counter the screens read.
private func residentGigabytes() -> Double {
    guard let counters = ProcessCounters.read() else { return -1.0 }
    return Double(counters.footprintBytes) / 1_073_741_824.0
}
#endif

/// A pointer to the library's chat, or to its stop handle.
///
/// The library says a chat belongs to the thread that opened it, and this type
/// carries that rule: a handle is only ever read or written on the engine
/// thread, or under this class's lock. It is `@unchecked Sendable` for the
/// compiler's sake, not because a handle may be used anywhere.
private struct EngineHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// The engine as this app's build provides it.
///
/// The apxrun library ties a chat to the thread that opened it, because MLX
/// keeps a GPU stream per thread. So every call that touches the model runs on
/// one thread of this class's own, a `Thread` and not a queue, and an
/// asynchronous call resumes when that thread is done. `stop()` is the one
/// exception: the library's stop handle may be signalled from any thread.
///
/// Nothing is created until the first call, so the launch path stays empty.
final class ApxEngineThread: NSObject, ApxEngine, @unchecked Sendable {
    private final class Job: NSObject {
        let work: () -> Void

        init(work: @escaping @Sendable () -> Void) {
            self.work = work
        }
    }

    private let queue = DispatchQueue(label: "org.example.apxel.engine-thread")
    private var thread: Thread?
    private let threadStarted = DispatchSemaphore(value: 0)
    private let lock = NSLock()

    #if APXEL_ENGINE
    private var chat: EngineHandle?
    // Engine thread only. Benchmarks and chat consume the same one-shot hint.
    private var unreadWeights: URL?

    private func beginReadAhead() -> Task<Void, Never>? {
        guard let file = unreadWeights else { return nil }
        unreadWeights = nil
        return WeightReadAhead.start(file)
    }

    // Engine thread only. Model families can share the allocator, never
    // a tokenizer, session pointer or the contents of an attention cache.
    private var activeWeights: URL?

    func onModelThread(_ weights: URL, prefetch: Bool = true, _ body: @escaping @Sendable () -> Void) {
        onEngineThread { [self] in
            let switching = activeWeights != weights
            if switching && activeWeights != nil {
                expiry?.cancel()
                expiry = nil
                apx_trim_model_cache()
            }
            activeWeights = weights
            let reader = switching && prefetch && !CommandLine.arguments.contains("--no-read-ahead")
                ? WeightReadAhead.start(weights) : nil
            defer { reader?.cancel() }
            body()
        }
    }

    // Only interactive transcription and classification views opt in. The
    // engine thread owns the cached object and all eviction operations.
    private var expiryID = 0
    private var reusable = false
    private var expiry: Task<Void, Never>?

    func allowReuse(_ enabled: Bool) {
        locked { reusable = enabled }
        if !enabled, queue.sync(execute: { thread != nil }) {
            onEngineThread { [self] in discardAuxiliary() }
        }
    }

    private func discardAuxiliary() {
        guard expiry != nil else { return }
        expiry?.cancel()
        expiry = nil
        apx_trim_model_cache()
    }

    private var canReuse: Bool {
        let system = ProcessInfo.processInfo
        return locked { reusable } && !system.isLowPowerModeEnabled &&
            [.nominal, .fair].contains(system.thermalState) && os_proc_available_memory() >= 768 << 20
    }

    private func onReusableModel(_ model: URL, _ body: @escaping @Sendable () -> Bool) {
        onModelThread(model) { [self] in
            let keep = canReuse
            if !keep { discardAuxiliary() }
            expiry?.cancel()
            expiry = nil
            apx_set_aux_reuse(keep ? 1 : 0)
            let success = body()
            guard keep, success, canReuse else {
                if keep { apx_trim_model_cache() }
                return
            }
            expiryID &+= 1
            let id = expiryID
            expiry = Task.detached(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: .seconds(20)) } catch { return }
                guard let self else { return }
                self.onEngineThread {
                    if self.expiry?.isCancelled == false && self.expiryID == id { self.discardAuxiliary() }
                }
            }
        }
    }

    private var pendingStop: EngineHandle?
    /// A stop asked for before the turn's stop handle exists. Cleared when the
    /// handle is made, when a turn ends, and by `close`.
    private var stopRequested = false
    #endif

    // MARK: - The thread

    private func ensureThread() {
        queue.sync {
            guard thread == nil else { return }
            let thread = Thread(target: self, selector: #selector(runLoop), object: nil)
            thread.name = "apxrun"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 << 20
            self.thread = thread
            thread.start()
            threadStarted.wait()
        }
    }

    @objc private func runLoop() {
        let runLoop = RunLoop.current
        runLoop.add(NSMachPort(), forMode: .default)
        threadStarted.signal()
        while runLoop.run(mode: .default, before: .distantFuture) {}
    }

    /// Schedules `body` on the engine thread and returns at once. The thread
    /// runs the jobs it is given one after another, in the order they came.
    func onEngineThread(_ body: @escaping @Sendable () -> Void) {
        ensureThread()
        perform(#selector(perform(job:)), on: thread!, with: Job(work: body), waitUntilDone: false)
    }

    @objc private func perform(job: Job) {
        job.work()
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    // MARK: - ApxEngine

    func buildInfo() -> String? {
        #if APXEL_ENGINE
        return apx_build_info().map { String(cString: $0) }
        #else
        return nil
        #endif
    }

    func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo {
        #if APXEL_ENGINE
        return try await withCheckedThrowingContinuation { continuation in
            onModelThread(model, prefetch: false) {
                var info = ApxOpenInfo()
                let handle = model.withUnsafeFileSystemRepresentation { modelPath in
                    tokenizer.withUnsafeFileSystemRepresentation { tokenizerPath in
                        apx_chat_open_timed(modelPath, tokenizerPath, &info)
                    }
                }
                guard let handle else {
                    continuation.resume(throwing: Self.error(nil))
                    return
                }
                apx_chat_set_stream_interval(handle, 40)
                self.locked { self.chat = EngineHandle(pointer: handle) }
                if info.mapped_bytes > 0, !CommandLine.arguments.contains("--no-read-ahead") {
                    self.unreadWeights = model
                }
                let line = apx_last_open_mapping_line().map { String(cString: $0) }
                continuation.resume(returning: EngineOpenInfo(
                    tokenizerSeconds: info.tokenizer_seconds, loadSeconds: info.load_seconds,
                    fileBytes: Int64(info.file_bytes), mappedBytes: info.mapped_bytes,
                    copiedBytes: info.copied_bytes, mappingLine: line))
            }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    func send(_ text: String, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        #if APXEL_ENGINE
        return try await turn(isReroll: false, text: text, maxTokens: maxTokens, onPiece: onPiece)
        #else
        throw EngineError.unavailable
        #endif
    }

    func plan(_ text: String, tools: String, maxTokens: Int,
              onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        #if APXEL_ENGINE
        return try await turn(isReroll: false, text: text, tools: tools, maxTokens: maxTokens, onPiece: onPiece)
        #else
        throw EngineError.unavailable
        #endif
    }

    func reroll(_ text: String?, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        #if APXEL_ENGINE
        return try await turn(isReroll: true, text: text, maxTokens: maxTokens, onPiece: onPiece)
        #else
        throw EngineError.unavailable
        #endif
    }

    func stop() {
        #if APXEL_ENGINE
        // The engine thread frees the pointer as soon as it clears pendingStop.
        locked {
            if let pendingStop {
                apx_stop_signal(pendingStop.pointer)
            } else {
                stopRequested = true
            }
        }
        #endif
    }

    func setThinking(_ on: Bool) {
        #if APXEL_ENGINE
        guard let handle = locked({ chat }) else { return }
        onEngineThread { apx_chat_set_thinking(handle.pointer, on ? 1 : 0) }
        #endif
    }

    func reset() {
        #if APXEL_ENGINE
        guard let handle = locked({ chat }) else { return }
        onEngineThread { apx_chat_reset(handle.pointer) }
        #endif
    }

    func turnCount() async throws -> Int {
        #if APXEL_ENGINE
        try await value { chat in Int(apx_chat_turns(chat)) }
        #else
        throw EngineError.unavailable
        #endif
    }

    func lastTokenIds() async throws -> [UInt32] {
        #if APXEL_ENGINE
        try await value { chat in Self.ids { buffer, capacity in apx_chat_last_token_ids(chat, buffer, capacity) } }
        #else
        throw EngineError.unavailable
        #endif
    }

    func lastPromptIds() async throws -> [UInt32] {
        #if APXEL_ENGINE
        try await value { chat in Self.ids { buffer, capacity in apx_chat_last_prompt_ids(chat, buffer, capacity) } }
        #else
        throw EngineError.unavailable
        #endif
    }

    func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int, engineTiming: Bool) async throws -> BenchRun {
        #if APXEL_ENGINE
        return try await withCheckedThrowingContinuation { continuation in
            onEngineThread {
                guard let handle = self.locked({ self.chat }) else {
                    continuation.resume(throwing: EngineError.notOpen)
                    return
                }
                let chat = handle.pointer
                let reader = self.beginReadAhead()
                defer { reader?.cancel() }
                let count = max(2, tokens)
                var ids = [UInt32](repeating: 0, count: count)
                var stamps = [Double](repeating: 0, count: count)
                var encode = [Double](repeating: 0, count: count)
                var eval = [Double](repeating: 0, count: count)
                let prompt = promptIds.map(String.init).joined(separator: ",")
                var result = ApxBenchResult()
                let code: Int32 = prompt.withCString { promptPointer in
                    var spec = ApxBenchSpec(prompt_ids: promptPointer, arm: arm.rawValue,
                                            tokens: Int32(count), engine_timing: engineTiming ? 1 : 0)
                    return ids.withUnsafeMutableBufferPointer { idsBuffer in
                        stamps.withUnsafeMutableBufferPointer { stampBuffer in
                            encode.withUnsafeMutableBufferPointer { encodeBuffer in
                                eval.withUnsafeMutableBufferPointer { evalBuffer in
                                    result.ids = idsBuffer.baseAddress
                                    result.stamp_ms = stampBuffer.baseAddress
                                    result.encode_ms = encodeBuffer.baseAddress
                                    result.eval_ms = evalBuffer.baseAddress
                                    return apx_chat_bench_arms(chat, &spec, &result)
                                }
                            }
                        }
                    }
                }
                guard code == 0, result.tokens > 0 else {
                    continuation.resume(throwing: Self.error(chat, code: code))
                    return
                }
                let produced = Int(result.tokens)
                continuation.resume(returning: BenchRun(
                    arm: arm, tokens: produced, firstTokenMs: result.first_token_ms,
                    kvMs: result.kv_ms, totalMs: result.total_ms,
                    ids: Array(ids.prefix(produced)), stampsMs: Array(stamps.prefix(produced)),
                    encodeMs: Array(encode.prefix(produced)), evalMs: Array(eval.prefix(produced))))
            }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    func close() {
        #if APXEL_ENGINE
        let handle: EngineHandle? = locked {
            let handle = chat
            chat = nil
            stopRequested = false
            return handle
        }
        guard let handle else { return }
        onEngineThread {
            self.unreadWeights = nil
            apx_chat_free(handle.pointer)
        }
        #endif
    }

    func classify(json: String, count: Int, model: URL) async throws -> [Float] {
        #if APXEL_ENGINE
        return try await withCheckedThrowingContinuation { continuation in
            onReusableModel(model) {
                let free = os_proc_available_memory()
                let warm = model.withUnsafeFileSystemRepresentation { apx_aux_is_warm($0) != 0 }
                let required = ModelManifest.all.first { $0.id == model.lastPathComponent }?.totalBytes ?? 0
                if free > 0 && free < (warm ? 0 : required) + (512 << 20) {
                    continuation.resume(throwing: EngineError.refused(word("Insufficient memory. Close other models or try d3-lite.")))
                    return false
                }
                var scores = [Float](repeating: 0, count: count)
                let code = model.withUnsafeFileSystemRepresentation { path in
                    apx_decide_scores(path, json, &scores, Int32(count))
                }
                if code == 0 {
                    continuation.resume(returning: scores)
                } else {
                    continuation.resume(throwing: EngineError.refused("Classification failed (\(code))"))
                }
                return code == 0
            }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32 {
        #if APXEL_ENGINE
        return try await withCheckedThrowingContinuation { continuation in
            onModelThread(model) {
                // The library loads a speech model for this call and releases it
                // after it, so this runs on the engine thread like every other
                // call that touches the GPU, and needs no open chat.
                let code = model.withUnsafeFileSystemRepresentation { modelPath in
                    wav.withUnsafeFileSystemRepresentation { wavPath in
                        report.withUnsafeFileSystemRepresentation { reportPath in
                            apx_tts_run(modelPath, request.text, request.voice, request.language,
                                        request.instruction, request.seed, wavPath, reportPath,
                                        residentGigabytes)
                        }
                    }
                }
                continuation.resume(returning: code)
            }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    func transcribe(_ request: TranscriptionRequest, model: URL, text: URL, report: URL) async throws -> Int32 {
        #if APXEL_ENGINE
        return try await withCheckedThrowingContinuation { continuation in
            onReusableModel(model) {
                let code = model.withUnsafeFileSystemRepresentation { modelPath in
                    request.wav.withUnsafeFileSystemRepresentation { wavPath in
                        text.withUnsafeFileSystemRepresentation { textPath in
                            report.withUnsafeFileSystemRepresentation { reportPath in
                                apx_asr_run(modelPath, wavPath, request.language, textPath, reportPath,
                                            residentGigabytes)
                            }
                        }
                    }
                }
                continuation.resume(returning: code)
                return code == 0
            }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    // MARK: - Calls on the engine thread

    #if APXEL_ENGINE
    private func value<T: Sendable>(_ body: @escaping @Sendable (OpaquePointer) -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            onEngineThread {
                guard let handle = self.locked({ self.chat }) else {
                    continuation.resume(throwing: EngineError.notOpen)
                    return
                }
                continuation.resume(returning: body(handle.pointer))
            }
        }
    }

    private func turn(isReroll: Bool, text: String?, tools: String? = nil, maxTokens: Int,
                      onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        try await withCheckedThrowingContinuation { continuation in
            onEngineThread {
                guard let handle = self.locked({ self.chat }) else {
                    continuation.resume(throwing: EngineError.notOpen)
                    return
                }
                let chat = handle.pointer
                // One stop handle per turn: a signalled one stays signalled.
                guard let stop = apx_stop_new() else {
                    continuation.resume(throwing: EngineError.refused("the engine would not make a stop handle"))
                    return
                }
                let early = self.locked { () -> Bool in
                    let early = self.stopRequested
                    self.stopRequested = false
                    self.pendingStop = EngineHandle(pointer: stop)
                    return early
                }
                if early { apx_stop_signal(stop) }
                // The sink is handed over unretained, so it must stay alive for
                // the whole call: the engine calls back into it until it returns.
                let reader = self.beginReadAhead()
                defer { reader?.cancel() }
                let sink = PieceSink { piece in
                    if piece.index == 1 { reader?.cancel() }
                    onPiece(piece)
                }
                let code: Int32 = withExtendedLifetime(sink) {
                    if isReroll {
                        return text.map { $0.withCString { pointer in
                            apx_chat_reroll_cancellable(chat, stop, pointer, Int32(maxTokens), sink.callback, sink.pointer)
                        } } ?? apx_chat_reroll_cancellable(chat, stop, nil, Int32(maxTokens), sink.callback, sink.pointer)
                    }
                    return (text ?? "").withCString { pointer in
                        if let tools {
                            return tools.withCString {
                                apx_chat_plan(chat, stop, pointer, $0, Int32(maxTokens), sink.callback, sink.pointer)
                            }
                        }
                        return apx_chat_send_cancellable(chat, stop, pointer, Int32(maxTokens), sink.callback, sink.pointer)
                    }
                }
                self.locked {
                    self.pendingStop = nil
                    self.stopRequested = false
                }
                apx_stop_free(stop)
                guard code == 0 else {
                    continuation.resume(throwing: Self.error(chat, code: code))
                    return
                }
                var stats = ApxChatStats()
                apx_chat_stats(chat, &stats)
                continuation.resume(returning: TurnStats(tokens: Int(stats.tokens), seconds: stats.seconds,
                                                         firstTokenSeconds: stats.first_token_seconds))
            }
        }
    }

    /// Asks for the count, then for the ids. `copy` fills a buffer and returns
    /// how many ids it copied; -1 on bad arguments.
    private static func ids(_ copy: (UnsafeMutablePointer<UInt32>?, Int32) -> Int32) -> [UInt32] {
        let count = copy(nil, 0)
        guard count > 0 else { return [] }
        var buffer = [UInt32](repeating: 0, count: Int(count))
        let copied = buffer.withUnsafeMutableBufferPointer { copy($0.baseAddress, Int32(count)) }
        guard copied > 0 else { return [] }
        return Array(buffer.prefix(Int(copied)))
    }

    /// The library's own words for a failure, read on the thread that made the call.
    private static func error(_ chat: OpaquePointer?, code: Int32 = 1) -> EngineError {
        let text = apx_chat_error(chat).map { String(cString: $0) }
            ?? "the engine failed without saying why"
        return code == 2 ? .badArguments(text) : .refused(text)
    }
    #endif
}

/// Hands the library's pieces to a Swift closure. The library calls this on the
/// engine thread; the closure is called on that thread too.
private final class PieceSink: @unchecked Sendable {
    private let onPiece: @Sendable (StreamPiece) -> Void
    private var index = 0
    let callback: ApxChatPieceFn
    /// Computed, not stored: an unretained pointer to self cannot be made
    /// until self is whole. The caller keeps the sink alive for the call.
    var pointer: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    init(_ onPiece: @escaping @Sendable (StreamPiece) -> Void) {
        self.onPiece = onPiece
        callback = { text, done, context in
            guard let context else { return }
            let sink = Unmanaged<PieceSink>.fromOpaque(context).takeUnretainedValue()
            sink.index += 1
            guard let text else { return }
            sink.onPiece(StreamPiece(text: String(cString: text), done: done != 0, index: sink.index))
        }
    }
}

private struct InteractiveInference: ViewModifier {
    let engine: ApxEngine
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        #if APXEL_ENGINE
        let thread = engine as? ApxEngineThread
        content
            .onChange(of: phase, initial: true) { thread?.allowReuse(phase == .active) }
            .onDisappear { thread?.allowReuse(false) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                thread?.allowReuse(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
                if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    thread?.allowReuse(false)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
                if ProcessInfo.processInfo.isLowPowerModeEnabled { thread?.allowReuse(false) }
            }
        #else
        content
        #endif
    }
}

extension View {
    func reuseWhileVisible(_ engine: ApxEngine) -> some View {
        modifier(InteractiveInference(engine: engine))
    }
}
