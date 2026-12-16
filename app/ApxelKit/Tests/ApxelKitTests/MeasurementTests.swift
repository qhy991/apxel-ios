import Foundation
import Testing

@testable import ApxelKit

/// An engine that answers from a script, for the measurement run. The times it
/// returns are made up for the test and are never printed as measurements.
private final class MeasuredEngine: ApxEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String] = []

    var benchFailure: String?

    var recorded: [String] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    private func record(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    func buildInfo() -> String? { "bridge=test\ntarget=test" }

    func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo {
        record("open")
        return EngineOpenInfo(tokenizerSeconds: 0.1, loadSeconds: 0.2, fileBytes: 100,
                              mappedBytes: 80, copiedBytes: 0, mappingLine: "80 B mapped\t0 B copied")
    }

    func send(_ text: String, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        throw EngineError.refused("send is not part of a measurement")
    }

    func reroll(_ text: String?, maxTokens: Int, onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats {
        throw EngineError.refused("reroll is not part of a measurement")
    }

    func stop() {}
    func setThinking(_ on: Bool) {}
    func reset() {}
    func turnCount() async throws -> Int { 0 }
    func lastTokenIds() async throws -> [UInt32] { [] }
    func lastPromptIds() async throws -> [UInt32] { [] }

    func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int, engineTiming: Bool) async throws -> BenchRun {
        record("bench \(arm.name) \(tokens) \(engineTiming)")
        if let benchFailure { throw EngineError.refused(benchFailure) }
        let stamps = (0 ..< tokens).map { 100 + 10 * Double($0) }
        return BenchRun(arm: arm, tokens: tokens, firstTokenMs: stamps[0], kvMs: 1, totalMs: stamps[tokens - 1],
                        ids: Array(repeating: 8, count: tokens), stampsMs: stamps,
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

@Suite("The measurement run")
struct MeasurementTests {
    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-measure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func placed(in root: URL) throws -> ModelStore {
        let entry = ModelManifest.miniCPM5_15B
        let store = ModelStore(root: root.appendingPathComponent("Models"))
        try FileManager.default.createDirectory(at: store.home(entry), withIntermediateDirectories: true)
        for file in entry.files { try Data("x".utf8).write(to: store.fileURL(entry, file)) }
        try JSONEncoder().encode(PlacementReceipt(modelId: entry.id, verifiedAt: "2026-12-14T00:00:00Z", files: []))
            .write(to: store.receiptURL(entry))
        return store
    }

    private static func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    @Test("Without --measure nothing is asked for, whatever else was passed")
    func absent() {
        #expect(MeasurementArguments([]) == .absent)
        #expect(MeasurementArguments(["--tab", "Chat", "--run", "x"]) == .absent)
    }

    @Test("A request must name a run, and the name is a name and not a path")
    func names() {
        #expect(MeasurementArguments(["--measure"]) == .invalid("--measure needs --run <name>"))
        for bad in ["", "../escape", "With Upper", "a/b", "a b", String(repeating: "a", count: 65)] {
            #expect(MeasurementArguments(["--measure", "--run", bad]) == .invalid(
                "--run takes 1 to 64 lowercase letters, digits and dashes, and no path"))
        }
        #expect(MeasurementArguments(["--measure", "--run", "e1-01"]) == .plan(
            MeasurementPlan(name: "e1-01", firstArm: .forward)!))
    }

    @Test("The arm, the token count and the interval are checked before anything runs")
    func counts() {
        func plan(_ extra: [String]) -> MeasurementPlan? {
            if case .plan(let plan) = MeasurementArguments(["--measure", "--run", "r"] + extra) { return plan }
            return nil
        }
        #expect(plan([])?.tokens == 32)
        #expect(plan([])?.intervalMilliseconds == 25)
        #expect(plan(["--first-arm", "sync"])?.firstArm == .sync)
        #expect(plan(["--tokens", "64", "--interval-ms", "50"])?.tokens == 64)
        #expect(plan(["--tokens", "64", "--interval-ms", "50"])?.intervalMilliseconds == 50)
        for bad in [["--first-arm", "fast"], ["--tokens", "1"], ["--tokens", "513"], ["--tokens", "x"],
                    ["--interval-ms", "4"], ["--interval-ms", "1001"], ["--interval-ms", "x"]] {
            #expect(plan(bad) == nil, "\(bad)")
        }
    }

    @Test("The first arm moves the order of the three, and every arm stays in the run")
    func armOrder() {
        #expect(MeasurementPlan(name: "r", firstArm: .forward)!.armOrder == [.forward, .sync, .device])
        #expect(MeasurementPlan(name: "r", firstArm: .sync)!.armOrder == [.sync, .device, .forward])
        #expect(MeasurementPlan(name: "r", firstArm: .device)!.armOrder == [.device, .forward, .sync])
    }

    @Test("The process clock counts from this process's start and moves with time")
    func clock() throws {
        let clock = try #require(ProcessClock.read())
        let first = clock.nowMilliseconds
        #expect(first > 0)
        Thread.sleep(forTimeInterval: 0.05)
        let second = clock.nowMilliseconds
        #expect(second > first)
        #expect(clock.milliseconds(sinceStart: clock.startTicks) == 0)
        // A tick before the start is a wrong number, not a crash.
        #expect(clock.milliseconds(sinceStart: clock.startTicks &- 1000) > 0)
    }

    @Test("A run opens the model, calls the three arms in order and ends with status done")
    func completeRun() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MeasuredEngine()
        let store = try Self.placed(in: root)
        let plan = try #require(MeasurementPlan(name: "run-1", firstArm: .sync, tokens: 8, intervalMilliseconds: 10))
        let result = await MeasurementRun(engine: engine, store: store, entry: ModelManifest.miniCPM5_15B,
                                          plan: plan, directory: root.appendingPathComponent("out")).run()
        #expect(result.status == .done)
        #expect(engine.recorded == ["open", "bench sync 8 false", "bench device 8 false",
                                    "bench forward 8 false", "close"])
        #expect(result.arms.map(\.arm) == [.sync, .device, .forward])
        #expect(result.arms.allSatisfy { $0.endMilliseconds >= $0.beginMilliseconds })
        #expect(result.arms[1].beginMilliseconds >= result.arms[0].endMilliseconds)

        let report = try Self.lines(result.reportURL)
        #expect(report.first == "# apxel-measurement 1")
        #expect(report.contains("# name\trun-1\tfirst_arm\tsync\ttokens\t8\tinterval_ms\t10"))
        #expect(report.contains("build\tbridge=test"))
        #expect(report.contains("build\ttarget=test"))
        // The loader's line is one field: a tab in it must not make it two.
        #expect(report.contains { $0.hasSuffix("mapping\t80 B mapped 0 B copied") })
        #expect(report.contains { $0.hasPrefix("phase\t1\topen\t") })
        // The phase number follows the arm, not the place of the call in the run, so
        // a sample row says which arm it belongs to without the report.
        for name in ["sync", "device", "forward"] {
            let arm = try #require(DecodeArm.allCases.first { $0.name == name })
            #expect(report.contains { $0.hasPrefix("phase\t\(2 + Int(arm.rawValue))\t\(name)\t") })
            #expect(report.contains { $0.hasPrefix("arm\t\(name)\tend_ms\t") && $0.contains("\ttokens\t8") })
            #expect(report.contains("arm\t\(name)\tids\t" + Array(repeating: "8", count: 8).joined(separator: ",")))
            #expect(report.contains { $0.hasPrefix("arm\t\(name)\tstamps_ms\t100.000,110.000") })
        }
        #expect(report.contains { $0.hasPrefix("phase\t5\tdone\t") })
        #expect(report.last == "status\tdone")

        let samples = try Self.lines(result.samplesURL)
        #expect(samples.first == MeasurementSampler.header)
        #expect(samples.count > 2)
        // Every sample is a whole row: the phases are 0..5 and the times never go back.
        var last = -1.0
        for row in samples.dropFirst() {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            #expect(fields.count == 9)
            let time = try #require(Double(fields[0]))
            #expect(time >= last)
            last = time
            #expect((0 ... 5).contains(try #require(Int(fields[1]))))
            #expect(!fields[2].isEmpty)
        }
    }

    @Test("A run keeps an event log of its stages, and a note after it is over goes nowhere")
    func eventLogOfRun() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MeasuredEngine()
        let store = try Self.placed(in: root)
        let plan = try #require(MeasurementPlan(name: "run-4", firstArm: .device, tokens: 4))
        let run = MeasurementRun(engine: engine, store: store, entry: ModelManifest.miniCPM5_15B,
                                 plan: plan, directory: root.appendingPathComponent("out"))
        run.note("lifecycle", "didBecomeActive")
        let result = await run.run()
        #expect(result.status == .done)
        #expect(result.eventsURL.lastPathComponent == "run-4.events.tsv")

        let events = try Self.lines(result.eventsURL)
        #expect(events.first == EventLog.header)
        #expect(events.contains { $0.hasSuffix("\trun\tstarted") })
        #expect(events.contains { $0.hasSuffix("\tstage\topen") })
        for name in ["device", "forward", "sync"] {
            #expect(events.contains { $0.hasSuffix("\tstage\tarm \(name)") })
        }
        // The note from before the run had no file to go to, so it is not in there.
        #expect(!events.contains { $0.contains("didBecomeActive") })
        // The run is over and its file is closed: a late note changes nothing.
        run.note("lifecycle", "didEnterBackground")
        #expect(try Self.lines(result.eventsURL) == events)
        var last = -1.0
        for row in events.dropFirst() {
            let fields = row.split(separator: "\t", omittingEmptySubsequences: false)
            #expect(fields.count == 3)
            let time = try #require(Double(fields[0]))
            #expect(time >= last)
            last = time
        }
    }

    @Test("The event log writes a heartbeat about once a second for as long as it is open")
    func heartbeat() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = try #require(ProcessClock.read())
        let log = try #require(EventLog(url: root.appendingPathComponent("e.tsv"), clock: clock))
        log.start()
        // Two starts would make two threads writing the same file.
        log.start()
        try await Task.sleep(for: .milliseconds(2500))
        log.note("lifecycle", "willResignActive")
        await log.finish()

        let lines = try Self.lines(root.appendingPathComponent("e.tsv"))
        #expect(lines.first == EventLog.header)
        let beats = lines.filter { $0.hasSuffix("\theartbeat\t") }
        #expect(beats.count >= 2 && beats.count <= 4, "\(beats.count) heartbeats in 2.5 s")
        #expect(lines.contains { $0.hasSuffix("\tlifecycle\twillResignActive") })
        // Closed: nothing is appended after finish.
        let count = lines.count
        log.note("lifecycle", "didEnterBackground")
        #expect(try Self.lines(root.appendingPathComponent("e.tsv")).count == count)
    }

    @Test("A run with nothing placed does not touch the engine and says so")
    func notPlaced() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MeasuredEngine()
        let store = ModelStore(root: root.appendingPathComponent("Models"))
        let plan = try #require(MeasurementPlan(name: "run-2", firstArm: .forward))
        let result = await MeasurementRun(engine: engine, store: store, entry: ModelManifest.miniCPM5_15B,
                                          plan: plan, directory: root.appendingPathComponent("out")).run()
        #expect(result.status == .notPlaced)
        #expect(engine.recorded.isEmpty)
        #expect(result.arms.isEmpty)
        #expect(try Self.lines(result.reportURL).last == "status\tnot-placed")
    }

    @Test("An engine that refuses leaves the arms it did run and says why it stopped")
    func failedRun() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = MeasuredEngine()
        let store = try Self.placed(in: root)
        let plan = try #require(MeasurementPlan(name: "run-3", firstArm: .device, tokens: 4))
        engine.benchFailure = "no Metal device"
        let result = await MeasurementRun(engine: engine, store: store, entry: ModelManifest.miniCPM5_15B,
                                          plan: plan, directory: root.appendingPathComponent("out")).run()
        #expect(result.status == .failed("no Metal device"))
        #expect(result.arms.isEmpty)
        let report = try Self.lines(result.reportURL)
        #expect(report.last == "status\tfailed\tno Metal device")
        #expect(report.contains { $0.hasPrefix("phase\t1\topen\t") })
        #expect(!report.contains { $0.hasPrefix("phase\t5") })
        // The samples are still there: the sampler ran from before the open.
        #expect(try Self.lines(result.samplesURL).first == MeasurementSampler.header)
    }
}
