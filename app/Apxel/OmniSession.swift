import ApxelKit
import AVFoundation
import Foundation
import ImageIO
import NaturalLanguage
import Observation
import os

/// Uses the iOS speech synthesizer, independent of the model and its weights.
@MainActor @Observable
final class OmniReader: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private var current: ObjectIdentifier?
    var speaking: Bool { current != nil }

    func speak(_ text: String) {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        if let language = NLLanguageRecognizer.dominantLanguage(for: text) {
            utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
        }
        current = ObjectIdentifier(utterance)
        synth.delegate = self
        synth.speak(utterance)
    }

    func stop() {
        current = nil
        synth.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finished(ObjectIdentifier(utterance))
    }

    private nonisolated func finished(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            if self?.current == id { self?.current = nil }
        }
    }
}

struct OmniAnswer: Sendable {
    let text: String
    let omitted: Int
    let tokens: Int
    let first: TimeInterval
    let elapsed: TimeInterval
}

#if APXEL_ENGINE
private final class VoiceChannel: Sendable {
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let sink: AsyncThrowingStream<Data, Error>.Continuation
    init(_ sink: AsyncThrowingStream<Data, Error>.Continuation) { self.sink = sink }
}

/// The C callback runs synchronously inside one engine thread call. Keep incomplete UTF-8
/// between tokens, and only publish a new full snapshot at most 20 times a second.
private final class OmniStream: @unchecked Sendable {
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let publish: @Sendable (String) -> Void
    let start = ProcessInfo.processInfo.systemUptime
    var first: Double?
    var previous = 0.0
    var bytes = Data()
    var count = 0

    init(_ publish: @escaping @Sendable (String) -> Void) { self.publish = publish }

    func append(_ piece: UnsafePointer<CChar>, _ n: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        if first == nil { first = now - start }
        count += 1
        bytes.append(UnsafeRawPointer(piece).assumingMemoryBound(to: UInt8.self), count: n)
        if now - previous >= 0.05, let text = String(data: bytes, encoding: .utf8) {
            publish(text)
            previous = now
        }
    }
}
#endif

actor OmniMedia {
    func downsample(_ data: Data, side: Int = 384) throws -> Data {
        precondition(side == 192 || side == 256 || side == 384)
        // Decode at the size we feed to the vision encoder. Respect camera orientation.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 640,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return try Self.pixels(thumb, side: side)
    }

    nonisolated static func pixels(_ thumb: CGImage, side: Int = 384) throws -> Data {
        precondition(side == 192 || side == 256 || side == 384)
        var pixels = Data(count: side * side * 4)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let canvas = CGContext(data: bytes.baseAddress, width: side, height: side,
                    bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            canvas.interpolationQuality = .high
            canvas.setFillColor(gray: 0.5, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: side, height: side))
            let scale = CGFloat(side) / CGFloat(max(thumb.width, thumb.height))
            let w = CGFloat(thumb.width) * scale, h = CGFloat(thumb.height) * scale
            canvas.draw(thumb, in: CGRect(x: (CGFloat(side) - w)/2, y: (CGFloat(side) - h)/2, width: w, height: h))
        }
        return pixels
    }

    func prepareAudio(_ file: URL) throws -> Data {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let audio = try AVAudioFile(forReading: file)
        guard audio.length > 0, Double(audio.length) / audio.processingFormat.sampleRate <= 30.05 else {
            throw EngineError.refused(word("Choose an audio clip up to 30 seconds long."))
        }
        return try AudioResample.monoSamples(audio, limit: 480_800)
    }
}

/// All pointer access, including destruction, is serialized by the shared engine thread.
final class OmniSession: @unchecked Sendable {
    #if APXEL_ENGINE
    private var pointer: OpaquePointer?

    private func configure() {
        if pointer == nil { pointer = apx_omni_create() }
        apx_omni_compact_prefix(pointer, UserDefaults.standard.bool(forKey: "omniCompactKV"))
    }

    private func schedule(_ engine: ApxEngineThread, _ folder: URL, _ work: @escaping @Sendable () -> Void) {
        let weights = ModelManifest.lfm3Omni.file(.weights)
        engine.onModelThread(weights.map { folder.appendingPathComponent($0.path) } ?? folder, work)
    }
    #endif

    // Open on the same serial queue as ask and free. If preparation fails
    // the next explicit question retries and reports the normal load error.
    func prepare(on engine: ApxEngine, folder: URL) {
        #if APXEL_ENGINE
        let system = ProcessInfo.processInfo
        guard !system.isLowPowerModeEnabled,
              system.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
        guard let file = ModelManifest.lfm3Omni.file(.weights) else { return }
        guard let engine = engine as? ApxEngineThread else { return }
        schedule(engine, folder) { [self] in
            guard pointer == nil else { return }
            configure()
            if apx_omni_prepare(pointer, folder.appendingPathComponent(file.path).path) != 0 {
                apx_omni_free(pointer)
                pointer = nil
            }
        }
        #endif
    }

    // Speculation is best effort. The engine always rechecks the bytes on ask.
    func stage(on engine: ApxEngine, folder: URL, data: Data, image: Bool) async {
        #if APXEL_ENGINE
        guard let engine = engine as? ApxEngineThread,
              let file = ModelManifest.lfm3Omni.file(.projector), !Task.isCancelled else { return }
        let stream = OmniStream { _ in }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                schedule(engine, folder) { [self] in
                    defer { done.resume() }
                    guard let pointer, !stream.cancelled.withLock({ $0 }) else { return }
                    self.configure()
                    data.withUnsafeBytes { bytes in
                        _ = apx_omni_stage(pointer, folder.appendingPathComponent(file.path).path,
                            bytes.bindMemory(to: UInt8.self).baseAddress, data.count, image, { _, _, raw in
                                guard let raw else { return false }
                                return !Unmanaged<OmniStream>.fromOpaque(raw).takeUnretainedValue().cancelled.withLock { $0 }
                            }, Unmanaged.passUnretained(stream).toOpaque())
                    }
                }
            }
        } onCancel: {
            stream.cancelled.withLock { $0 = true }
        }
        #endif
    }

    func releaseModel(on engine: ApxEngine) {
        #if APXEL_ENGINE
        (engine as? ApxEngineThread)?.onEngineThread { [self] in
            apx_omni_free(pointer)
            pointer = nil
        }
        #endif
    }

    func voice(on engine: ApxEngine, folder: URL, text: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { sink in
            #if APXEL_ENGINE
            guard let engine = engine as? ApxEngineThread,
                  let weights = ModelManifest.lfm3Omni.file(.weights),
                  let projector = ModelManifest.lfm3Omni.file(.projector) else {
                sink.finish(throwing: EngineError.unavailable)
                return
            }
            let channel = VoiceChannel(sink)
            sink.onTermination = { [weak channel] _ in channel?.cancelled.withLock { $0 = true } }
            schedule(engine, folder) { [self] in
                guard !channel.cancelled.withLock({ $0 }) else { return }
                configure()
                let code = apx_omni_voice_stream(pointer, folder.appendingPathComponent(weights.path).path,
                    folder.appendingPathComponent(projector.path).path, text, { piece, size, context in
                        guard let context else { return false }
                        let channel = Unmanaged<VoiceChannel>.fromOpaque(context).takeUnretainedValue()
                        if channel.cancelled.withLock({ $0 }) { return false }
                        if let piece {
                            if case .terminated = channel.sink.yield(Data(bytes: piece, count: size)) { return false }
                        }
                        return true
                    }, Unmanaged.passUnretained(channel).toOpaque())
                switch code {
                case 0: sink.finish()
                case 1: sink.finish(throwing: CancellationError())
                default: sink.finish(throwing: EngineError.refused(word("Could not generate the voice preview.")))
                }
            }
            #else
            sink.finish(throwing: EngineError.unavailable)
            #endif
        }
    }

    enum SpeechLanguage: Int32 { case english = 1, chinese = 2 }

    func ask(on engine: ApxEngine, folder: URL, question: String, history: [[String]], photo: Data, sound: Data, limit: Int,
             asr: SpeechLanguage? = nil, publish: @escaping @Sendable (String) -> Void) async throws -> OmniAnswer {
        #if APXEL_ENGINE
        guard let engine = engine as? ApxEngineThread else { throw EngineError.unavailable }
        let stream = OmniStream(publish)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                schedule(engine, folder) { [self] in
                    continuation.resume(with: Result {
                        try run(folder: folder, question: question, history: history, photo: photo,
                                sound: sound, limit: limit, asr: asr, stream: stream)
                    })
                }
            }
        } onCancel: {
            stream.cancelled.withLock { $0 = true }
        }
        #else
        throw EngineError.unavailable
        #endif
    }

    #if APXEL_ENGINE
    private func run(folder: URL, question: String, history: [[String]], photo: Data, sound: Data,
                     limit: Int, asr: SpeechLanguage?, stream: OmniStream) throws -> OmniAnswer {
        guard !stream.cancelled.withLock({ $0 }) else { throw CancellationError() }
        let entry = ModelManifest.lfm3Omni
        guard let weights = entry.file(.weights), let projector = entry.file(.projector) else {
            throw EngineError.notOpen
        }
        configure()
        var omitted = 0
        while true {
            let context = String(decoding: try JSONEncoder().encode(Array(history.dropFirst(omitted))), as: UTF8.self)
            let code = photo.withUnsafeBytes { picture in
                sound.withUnsafeBytes { audio in
                    apx_omni_request(pointer, folder.appendingPathComponent(weights.path).path,
                                 folder.appendingPathComponent(projector.path).path, question, context,
                                 picture.bindMemory(to: UInt8.self).baseAddress, photo.count,
                                 audio.bindMemory(to: UInt8.self).baseAddress, sound.count,
                                 Int32(limit), asr?.rawValue ?? 0, { piece, n, raw in
                        guard let raw else { return false }
                        let output = Unmanaged<OmniStream>.fromOpaque(raw).takeUnretainedValue()
                        if output.cancelled.withLock({ $0 }) { return false }
                        if let piece {
                            output.append(piece, n)
                        }
                        return true
                    }, Unmanaged.passUnretained(stream).toOpaque())
                }
            }
            switch code {
            case 0: break
            case 6 where omitted < history.count:
                omitted += 1
                continue
            case 1: throw CancellationError()
            case 2:
                apx_omni_free(pointer)
                pointer = nil
                throw EngineError.refused(word("Omni could not load. Check the model files and available memory."))
            case 3: throw EngineError.refused(word("Unable to process the attachment. Try a different photo or audio clip."))
            case 4: throw EngineError.refused(word("Shorten the question or audio, and remove special model tokens."))
            default: throw EngineError.refused(word("Omni could not generate an answer."))
            }
            break
        }
        let result = String(decoding: stream.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw EngineError.refused(word("Omni could not generate an answer.")) }
        return OmniAnswer(text: result, omitted: omitted, tokens: stream.count, first: stream.first ?? 0,
                          elapsed: ProcessInfo.processInfo.systemUptime - stream.start)
    }
    #endif
}

/// The audio player consumes mono Float32 buffers as they arrive. Retain
/// the engine until the last scheduled buffer has actually reached the output.
@MainActor @Observable
final class OmniPlayback {
    private var audio: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var epoch = 0
    private var pending = 0
    private var complete = false
    private var lastDeadline: TimeInterval = 0
    var isPlaying: Bool { player != nil }

    nonisolated static func buffer(_ bytes: Data, rate: Double = 24_000, seconds: Int = 6) throws -> AVAudioPCMBuffer {
        guard (8_000...96_000).contains(rate), (1...30).contains(seconds),
              !bytes.isEmpty, bytes.count % 4 == 0, bytes.count / 4 <= Int(rate * Double(seconds)),
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(bytes.count / 4)),
              let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        buffer.frameLength = buffer.frameCapacity
        bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel, count: bytes.count))
        return buffer
    }

    private var microphone: Task<Void, Never>?
    private var capture: ReplyInterruption?
    private(set) var interrupted = false

    // Audio callbacks run on the render thread. Copy only the mono channel
    // here. All state changes, metering and player operations run on MainActor.
    fileprivate nonisolated static func tap(_ receive: @escaping @Sendable (Data) -> Void) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            receive(Data(bytes: channel, count: Int(buffer.frameLength) * 4))
        }
    }

    private func monitor(_ engine: AVAudioEngine) throws {
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        let format = input.outputFormat(forBus: 0)
        guard input.isVoiceProcessingEnabled, format.channelCount > 0, !format.isInterleaved,
              format.commonFormat == .pcmFormatFloat32,
              let state = ReplyInterruption(rate: format.sampleRate) else { throw EngineError.unavailable }
        capture = state
        let id = epoch
        // One ordered consumer prevents independent tasks from reordering
        // adjacent buffers. Bound the queue if the UI stalls.
        let (buffers, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(24))
        input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.tap { data in
            sink.yield(data)
        })
        microphone = Task { @MainActor [weak self] in
            for await data in buffers {
                guard let self, self.epoch == id, !Task.isCancelled else { return }
                self.capture?.append(data)
                if self.capture?.started == true && !self.interrupted {
                    self.interrupted = true
                    self.lastDeadline = ProcessInfo.processInfo.systemUptime + 32
                    self.player?.stop()
                }
                if self.capture?.finished == true { return }
            }
        }
    }

    func enqueue(_ bytes: Data, listen: Bool = false) throws {
        guard !interrupted else { return }
        let buffer = try Self.buffer(bytes)
        if player == nil {
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            let session = AVAudioSession.sharedInstance()
            audio = engine
            player = node
            do {
                if listen {
                    try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
                } else {
                    try session.setCategory(.playback, mode: .spokenAudio)
                }
                try session.setActive(true)
                if listen { try monitor(engine) }
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: buffer.format)
                try engine.start()
            } catch {
                stop()
                if listen { throw EngineError.refused(word("Voice interruption is unavailable on this audio route. Turn it off and try again.")) }
                throw error
            }
        }
        guard let player else { throw EngineError.unavailable }
        let id = epoch
        pending += 1
        lastDeadline = ProcessInfo.processInfo.systemUptime + 10
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.epoch == id else { return }
                self.pending -= 1
                if !self.interrupted && self.pending == 0 && self.complete { self.stop() }
            }
        }
        if !player.isPlaying { player.play() }
    }

    func finish() {
        complete = true
        if !interrupted && pending == 0 { stop() }
    }

    func drain() async throws -> ReplyInterruption? {
        finish()
        while isPlaying {
            try Task.checkCancellation()
            if interrupted, let capture, capture.finished {
                stop()
                return capture
            }
            if ProcessInfo.processInfo.systemUptime > lastDeadline {
                stop()
                throw EngineError.refused(word("Could not start playback."))
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    func stop() {
        epoch += 1
        pending = 0
        complete = false
        interrupted = false
        microphone?.cancel()
        microphone = nil
        if capture != nil { audio?.inputNode.removeTap(onBus: 0) }
        capture = nil
        guard player != nil else { return }
        if player?.isPlaying == true { player?.stop() }
        audio?.stop()
        player = nil
        audio = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

extension OmniMedia {
    func resampleSpeech(_ pcm: Data, rate: Double = 24_000) throws -> Data {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: temp) }
        let buffer = try OmniPlayback.buffer(pcm, rate: rate, seconds: 30)
        do {
            let file = try AVAudioFile(forWriting: temp, settings: buffer.format.settings)
            try file.write(from: buffer)
        }
        return try prepareAudio(temp)
    }
}

/// Keep one echo-cancelled input and output route for the lifetime of a call.
/// No audio session transitions between user speech, inference and playback.
@MainActor
final class CallAudio {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var stream: AsyncStream<Data>.Continuation?
    private var generation = 0
    private var pending = 0
    private var tail: TimeInterval = 0
    private(set) var rate = 0.0
    var playing: Bool { pending > 0 || ProcessInfo.processInfo.systemUptime < tail }
    var running: Bool { engine?.isRunning == true }

    func connect() throws -> AsyncStream<Data> {
        let session = AVAudioSession.sharedInstance()
        let audio = AVAudioEngine()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            engine = audio
            let input = audio.inputNode
            try input.setVoiceProcessingEnabled(true)
            let format = input.outputFormat(forBus: 0)
            guard input.isVoiceProcessingEnabled, format.channelCount > 0, !format.isInterleaved,
                  format.commonFormat == .pcmFormatFloat32, (8000...96000).contains(format.sampleRate),
                  let speech = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1) else {
                throw EngineError.unavailable
            }
            rate = format.sampleRate
            let (data, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(24))
            input.installTap(onBus: 0, bufferSize: 1024, format: nil, block: OmniPlayback.tap { sink.yield($0) })
            stream = sink
            let node = AVAudioPlayerNode()
            audio.attach(node)
            audio.connect(node, to: audio.mainMixerNode, format: speech)
            player = node
            try audio.start()
            return data
        } catch {
            stop()
            throw error
        }
    }

    func speak(_ data: Data) throws {
        guard running, let player else { throw EngineError.unavailable }
        let buffer = try OmniPlayback.buffer(data)
        let ticket = generation
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == ticket else { return }
                self.pending -= 1
                if self.pending == 0 { self.tail = ProcessInfo.processInfo.systemUptime + 0.12 }
            }
        }
        if !player.isPlaying { player.play() }
    }

    func interrupt() {
        generation &+= 1
        if player?.isPlaying == true { player?.stop() }
        pending = 0
        tail = 0
    }

    func stop() {
        interrupt()
        guard let engine else { return }
        if let stream {
            stream.finish()
            engine.inputNode.removeTap(onBus: 0)
        }
        stream = nil
        engine.stop()
        player = nil
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
