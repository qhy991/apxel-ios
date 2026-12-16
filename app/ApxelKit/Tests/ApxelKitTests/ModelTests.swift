import Foundation
import Testing

@testable import ApxelKit

/// An engine that answers from a script. It records what it was asked, so a
/// test can check what the model did with an engine, and it never pretends to
/// have measured anything: the numbers here are made up for the test.
private final class ScriptedEngine: ApxEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    var benchFailure: String?
    var rejectChat = false
    var burstCount: Int?
    var benchIds: [UInt32] = ReferenceCapture.greedyIds
    /// Stamp 0 at 100 ms, then steps of 10 ms.
    var benchStamps: [Double] = (0 ..< ReferenceCapture.tokens).map { 100 + 10 * Double($0) }
    /// When true, `send` waits after its second piece until `resume()` is called.
    var pausesBeforeLastPiece = false
    private var gate: CheckedContinuation<Void, Never>?
    private var resumed = false

    /// Lets a paused `send` finish. Calling it when nothing waits is harmless,
    /// so a test can resume before the turn starts without racing it.
    func resume() {
        lock.lock()
        resumed = true
        let waiting = gate
        gate = nil
        lock.unlock()
        waiting?.resume()
    }

    private func waitForResume() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if resumed {
                lock.unlock()
                continuation.resume()
            } else {
                gate = continuation
                lock.unlock()
            }
        }
    }

    func record(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    var recorded: [String] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    func buildInfo() -> String? { "bridge=test" }

    func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo {
        record("open")
        return EngineOpenInfo(tokenizerSeconds: 0.1, loadSeconds: 0.2, fileBytes: 100,
                              mappedBytes: 80, copiedBytes: 0, mappingLine: "80 B mapped, 0 B copied")
    }

    func send(_ text: String, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        record("send \(text)")
        if rejectChat { throw EngineError.refused("context full") }
        if let count = burstCount {
            for i in 0..<count {
                onPiece(StreamPiece(text: String(i), done: false, index: i + 1))
            }
            onPiece(StreamPiece(text: count > 0 ? "final" : "", done: true, index: count + 1))
            return TurnStats(tokens: count, seconds: 1, firstTokenSeconds: count > 0 ? 0.1 : -1)
        }
        onPiece(StreamPiece(text: "你", done: false, index: 1))
        // A pause, so that the time since the first piece is a real interval.
        try await Task.sleep(for: .milliseconds(10))
        onPiece(StreamPiece(text: "你好", done: false, index: 2))
        if pausesBeforeLastPiece { await waitForResume() }
        onPiece(StreamPiece(text: "你好", done: true, index: 3))
        return TurnStats(tokens: 2, seconds: 2.0, firstTokenSeconds: 0.5)
    }

    func reroll(_ text: String?, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        record("reroll \(text ?? "same words")")
        if rejectChat { throw EngineError.refused("context full") }
        onPiece(StreamPiece(text: "别的", done: true, index: 1))
        return TurnStats(tokens: 1, seconds: 1.0, firstTokenSeconds: 0.5)
    }

    func stop() { record("stop") }
    func setThinking(_ on: Bool) { record("thinking \(on)") }
    func reset() { record("reset") }
    func turnCount() async throws -> Int { recorded.filter { $0.hasPrefix("send ") }.count }
    func lastTokenIds() async throws -> [UInt32] { [8, 220] }
    func lastPromptIds() async throws -> [UInt32] { [0] }

    func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int, engineTiming: Bool) async throws -> BenchRun {
        record("bench \(arm.name)")
        if let benchFailure { throw EngineError.refused(benchFailure) }
        return BenchRun(arm: arm, tokens: tokens, firstTokenMs: benchStamps[0], kvMs: 1, totalMs: benchStamps[tokens - 1],
                        ids: Array((arm == .device ? benchIds : ReferenceCapture.greedyIds).prefix(tokens)), stampsMs: benchStamps,
                        encodeMs: Array(repeating: -1, count: tokens), evalMs: Array(repeating: -1, count: tokens))
    }

    /// This script answers the chat and measurement paths; a speech or
    /// transcription run is not one of them.
    func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32 {
        throw EngineError.refused("speak is not part of this script")
    }

    func transcribe(_ request: TranscriptionRequest, model: URL, text: URL,
                    report: URL) async throws -> Int32 {
        throw EngineError.refused("transcribe is not part of this script")
    }

    func close() { record("close") }
}

@Suite("The model behind the screens")
@MainActor
struct ModelTests {
    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A three-file model small enough to hash in a test.
    private static func smallEntry() -> ModelEntry {
        ModelEntry(id: "small", displayName: "small", purpose: .chat, files: [
            ModelFile(role: .weights, path: "weights.bin", bytes: 3,
                      sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            ModelFile(role: .tokenizer, path: "tokenizer.json", bytes: 0,
                      sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            ModelFile(role: .chatTemplate, path: "chat_template.jinja", bytes: 1,
                      sha256: "2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881"),
        ])
    }

    /// A model whose entry is already placed, so the engine can be opened.
    private static func placed(_ engine: ApxEngine, in root: URL) throws -> ApxelModel {
        let entry = smallEntry()
        let store = ModelStore(root: root.appendingPathComponent("Models"))
        try FileManager.default.createDirectory(at: store.home(entry), withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: store.fileURL(entry, try #require(entry.file(.weights))))
        try Data().write(to: store.fileURL(entry, try #require(entry.file(.tokenizer))))
        try Data("x".utf8).write(to: store.fileURL(entry, try #require(entry.file(.chatTemplate))))
        try JSONEncoder().encode(PlacementReceipt(modelId: "small", verifiedAt: "2026-12-13T00:00:00Z", files: []))
            .write(to: store.receiptURL(entry))
        let model = ApxelModel(engine: engine, store: store, entry: entry)
        model.refresh()
        return model
    }

    @Test("Creating the model and looking at the disk asks the engine for nothing")
    func launchPathIsQuiet() throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = ApxelModel(engine: engine, store: ModelStore(root: root))
        #expect(engine.recorded.isEmpty)
    }

    @Test("An unplaced model cannot be opened and the engine is not asked")
    func openNeedsPlacement() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ApxelModel(engine: engine, store: ModelStore(root: root))
        model.refresh()
        await model.openModel()
        #expect(!model.isOpen)
        #expect(engine.recorded.isEmpty)
    }

    @Test("Opening builds the ledger from the loader's line and the kernel's counters")
    func openBuildsLedger() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        #expect(model.isPlaced)
        await model.openModel()
        #expect(model.isOpen)
        let ledger = try #require(model.ledger)
        #expect(ledger.mapped.bytes == 80)
        #expect(ledger.loaderSaysNothingCopied)
        #expect(ledger.footprint.bytes > 0)
        #expect(ledger.footprintOfMapped != nil)
        // The engine opens with reasoning on; the switch must say so, and say it to the engine.
        #expect(model.thinking)
        #expect(engine.recorded.last == "thinking true")
        model.thinking = false
        #expect(engine.recorded.last == "thinking false")
    }

    @Test("A turn stores the streamed reply, and a re-roll replaces it")
    func chatTurn() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        await model.send("你好")
        #expect(model.messages.map(\.text) == ["你好", "你好"])
        #expect(model.streamingText == nil)
        #expect(model.turnCount == 1)
        let stats = try #require(model.turnStats)
        #expect(stats.tokens == 2)
        #expect(model.lastRate == 1.0 / 1.5)

        await model.reroll("换个说法")
        #expect(model.messages.map(\.text) == ["换个说法", "别的"])
        #expect(engine.recorded.contains("reroll 换个说法"))

        await model.reroll()
        #expect(engine.recorded.contains("reroll same words"))
    }

    @Test("The live rate is the tokens after the first over the time since the first")
    func liveRate() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()

        // The engine publishes two tokens and then waits. The last piece comes
        // after the resume and only repeats the finished reply: it is not a token.
        engine.pausesBeforeLastPiece = true
        defer { engine.resume() }
        let turn = Task { await model.send("你好") }
        for _ in 0 ..< 200 where model.liveTokens == 0 {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(model.turnRunning)
        #expect(model.liveTokens == 1)
        let seconds = try #require(model.liveSeconds)
        #expect(seconds > 0)
        #expect(model.liveRate == 1 / seconds)

        engine.resume()
        await turn.value
        #expect(model.liveTokens == 1)
    }

    @Test("A fast producer can skip frames without dropping the final answer or counting the final callback")
    func burst() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        engine.burstCount = 512
        await model.send("test")
        #expect(model.liveTokens == 511)
        #expect(model.messages.last?.text == "final")
        await model.runSelectedArm()
        #expect(model.samples.first?.firstCallAfterOpen == false)
        engine.burstCount = 0
        await model.send("stop")
        #expect(model.messages.last?.role == .assistant)
        #expect(model.liveTokens == 0)
        await model.reroll("retry")
        #expect(model.messages.map(\.text) == ["test", "final", "retry", "别的"])
    }

    @Test("Refused edits and sends preserve the last complete turn")
    func failedTurn() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        await model.send("first")
        let before = model.messages
        engine.rejectChat = true
        await model.reroll("second")
        #expect(model.messages == before)
        await model.send("third")
        #expect(model.messages == before)
        #expect(model.failure == .engine("context full"))
        #expect(!model.busy)
    }

    @Test("A failed measurement releases the run controls")
    func chatFailure() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        // The scripted engine never fails a send; a refused bench shows the same path for errors.
        engine.benchFailure = "no Metal device"
        await model.runSelectedArm()
        #expect(model.failure == .engine("no Metal device"))
        #expect(model.failure?.message == "no Metal device")
        #expect(model.samples.isEmpty)
        #expect(!model.busy)
    }

    @Test("Interleaved rounds run each arm once and move the starting arm")
    func interleaving() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        await model.runInterleaved(rounds: 2)
        // Round 0 starts with forward, round 1 with sync, so no arm always goes first.
        #expect(engine.recorded.filter { $0.hasPrefix("bench") }
            == ["bench forward", "bench sync", "bench device", "bench sync", "bench device", "bench forward"])
        #expect(model.samples.count == 6)
        #expect(model.samples.filter(\.firstCallAfterOpen).map(\.run.arm) == [.forward])
        #expect(model.coldTtft(arm: .forward)?.count == 1)
        #expect(model.coldTtft(arm: .device) == nil)
        // forward went first only in round 0; sync and device were never first.
        #expect(model.warmTtft(arm: .forward)?.count == 1)
        #expect(model.warmTtft(arm: .sync)?.count == 2)
        #expect(model.warmTtft(arm: .device)?.count == 2)
    }

    @Test("The three arms with the reference ids are identical and match the reference")
    func armIdentity() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try Self.placed(engine, in: root)
        await model.openModel()
        await model.runInterleaved(rounds: 1)
        let identity = try #require(model.armIdentity)
        #expect(identity.identical)
        #expect(identity.matchesReference == true)

        // Only one arm now disagrees, and only in the second batch.
        engine.benchIds[4] = 0
        await model.runInterleaved(rounds: 1)
        let changed = try #require(model.armIdentity)
        #expect(changed.runs.count == 3)
        #expect(changed.difference?.index == 4)
        #expect(!changed.identical)
        #expect(changed.matchesReference == false)
    }

    @Test("A refused import keeps what was there and says what differs")
    func refusedImport() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ApxelModel(engine: engine, store: ModelStore(root: root))
        model.refresh()
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for file in model.entry.files {
            try Data("abd".utf8).write(to: source.appendingPathComponent(file.path))
        }
        await model.importPickedFiles(model.entry.files.map { source.appendingPathComponent($0.path) })
        #expect(model.deployment.isRefused)
        // The template is the smallest file, so it is checked first and the import stops there.
        #expect(model.refusalReasons.count == 1)
        #expect(model.refusalReasons[0].contains("chat_template.jinja"))
        #expect(!model.isPlaced)
        #expect(model.failure == nil)
        #expect(!FileManager.default.fileExists(atPath: model.store.staging(model.entry).path))
    }

    @Test("Picked files are matched by the manifest's names, and every name must be there")
    func pickedFiles() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ApxelModel(engine: engine, store: ModelStore(root: root))
        await model.importPickedFiles([root.appendingPathComponent("weights.bin")])
        #expect(model.failure == .missingFile("chat_template.jinja"))
        #expect(model.failure?.message == "no file named chat_template.jinja was picked")
        #expect(!model.busy)
        #expect(model.deployment == .nothingImported)

        // Files with the right names but the wrong bytes still go through the digest check.
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for file in model.entry.files {
            try Data("abd".utf8).write(to: source.appendingPathComponent(file.path))
        }
        await model.importPickedFiles(model.entry.files.map { source.appendingPathComponent($0.path) })
        #expect(model.deployment.isRefused)
        #expect(model.refusalReasons.count == 1)
    }

    @Test("A folder import places the model and removes the folder; a refused one keeps it")
    func folderImport() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = Self.smallEntry()
        let store = ModelStore(root: root.appendingPathComponent("Models"))
        let model = ApxelModel(engine: engine, store: store, entry: entry)
        let folder = store.incoming("incoming")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("abd".utf8).write(to: folder.appendingPathComponent("weights.bin"))
        try Data().write(to: folder.appendingPathComponent("tokenizer.json"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("chat_template.jinja"))

        // The weights differ, so nothing is placed and the folder stays for another try.
        let refused = await model.importFolder(named: "incoming")
        #expect(refused?.isRefused == true)
        #expect(model.refusalReasons.count == 1)
        #expect(!model.isPlaced)
        #expect(FileManager.default.fileExists(atPath: folder.path))

        try Data("abc".utf8).write(to: folder.appendingPathComponent("weights.bin"))
        let placed = await model.importFolder(named: "incoming")
        #expect(placed?.isPlaced == true)
        #expect(model.isPlaced)
        #expect(model.receipt?.files.count == 3)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(!FileManager.default.fileExists(atPath: store.staging(entry).path))
    }

    @Test("An address that is not http or https is refused before anything starts")
    func badDownloadAddress() async throws {
        let engine = ScriptedEngine()
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = ApxelModel(engine: engine, store: ModelStore(root: root))
        await model.importFromURL("ftp://example.com/models")
        #expect(model.failure == .address)
        #expect(!model.busy)
        #expect(ApxelModel.downloadURL(" http://192.168.1.10:8000/ ")?.host == "192.168.1.10")
        #expect(ApxelModel.downloadURL("192.168.1.10:8000") == nil)
        #expect(ApxelModel.downloadURL("https://") == nil)
    }

    @Test("A launch that opens a model takes one kind; a launch that opens none takes either")
    func modelArgumentPurposes() throws {
        let chat = ModelManifest.miniCPM5_15B.id
        let speech = ModelManifest.qwen3TTS.id
        // The launch that failed on the phone: an import names the speech model
        // whose files it wants and opens nothing, so it is accepted as it stands.
        #expect(ModelArguments(["--model", speech, "--import", "qwen3-tts"], purpose: nil).chosen
            == ModelManifest.qwen3TTS)
        // The tabs and an import work with either kind, and the model they name
        // is the one whose files they show and copy.
        #expect(ModelArguments(["--model", speech], purpose: nil).chosen == ModelManifest.qwen3TTS)
        #expect(ModelArguments(["--model", chat], purpose: nil).chosen == ModelManifest.miniCPM5_15B)
        // A launch that names no model gets the manifest's chat model.
        #expect(ModelArguments([], purpose: nil).chosen == ModelManifest.miniCPM5_15B)
        // A speech run opens a speech model and a measurement opens a chat one.
        #expect(ModelArguments(["--model", speech], purpose: .speech).chosen == ModelManifest.qwen3TTS)
        #expect(ModelArguments(["--model", chat], purpose: .speech).reason
            == "--model: \(chat) is a chat model")
        #expect(ModelArguments(["--model", speech], purpose: .chat).reason
            == "--model: \(speech) is a speech model")
        #expect(ModelArguments(["--model", speech], purpose: .chat).chosen == nil)
        // A transcription run opens a transcription model, and either other kind
        // is refused by its own name.
        let transcription = ModelManifest.whisperLargeV3Turbo.id
        #expect(ModelArguments(["--model", transcription], purpose: nil).chosen
            == ModelManifest.whisperLargeV3Turbo)
        #expect(ModelArguments(["--model", transcription], purpose: .transcription).chosen
            == ModelManifest.whisperLargeV3Turbo)
        #expect(ModelArguments(["--model", speech], purpose: .transcription).reason
            == "--model: \(speech) is a speech model")
        #expect(ModelArguments([], purpose: .transcription).chosen == ModelManifest.whisperLargeV3Turbo)
        // A launch with no `--model` opens the kind the purpose asks for.
        #expect(ModelArguments([], purpose: .speech).chosen == ModelManifest.qwen3TTS)
        // An id the manifest does not hold names the ids it does.
        #expect(ModelArguments(["--model", "no-such-model"], purpose: nil).reason
            == "--model takes one of: \(ModelManifest.all.map(\.id).joined(separator: ", "))")
    }

    @Test("The Whisper entry is the transcription default, with the three files its loader reads")
    func whisperEntry() throws {
        let entry = ModelManifest.whisperLargeV3Turbo
        #expect(entry.purpose == .transcription)
        #expect(ModelManifest.entry(id: entry.id) == entry)
        #expect(ModelManifest.defaultEntry(for: .transcription) == entry)
        // The loader reads a config, one set of 4-bit weights and a tiktoken file;
        // its folder also holds a model card, which is not part of the placement.
        #expect(entry.files.map(\.role) == [.config, .weights, .tokenizer])
        #expect(entry.files.map(\.path) == ["config.json", "model.safetensors", "multilingual.tiktoken"])
        #expect(entry.files.map(\.bytes) == [341, 463_462_982, 816_730])
        // A transcription model is never opened, so it holds no chat files.
        #expect(entry.chat == nil)
    }
}
