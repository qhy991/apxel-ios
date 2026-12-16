import Foundation
import Testing

@testable import ApxelKit

@Suite("Speech: the request, the engine's report, and the run")
struct SpeechTests {
    /// The engine's report as the Mac run wrote it: every line the parser
    /// reads, with the values that run produced
    /// (/tmp/speech-mac-1.report.txt).
    static let macReport = """
    === Apx15B apxinf tts ===
    model          /tmp/models/Qwen3-TTS-12Hz-1.7B-CustomVoice
    text           "你好，这是在手机上合成的一段语音。"
    voice          ryan
    language       auto
    instruction    ""
    seed           1234
    resident       0.00 GiB at start
    load           1.596 s, resident 4.74 GiB
    sample rate    24000 Hz (contract 24000)
    audio          120960 samples, 5.040 s, complete true
    level          rms 0.0740, peak 0.5078, 0 samples outside [-1, 1]
    synthesize     2.478 s, 0.49x realtime
    resident       5.19 GiB
    wav            241964 bytes -> /tmp/speech-mac-1.wav
    done
    """

    @Test("The engine's report is read back field by field")
    func readsTheEngineReport() throws {
        let report = try #require(SpeechReport.parse(Self.macReport))
        #expect(report.sampleRateHz == 24_000)
        #expect(report.contractSampleRateHz == 24_000)
        #expect(report.samples == 120_960)
        #expect(report.seconds == 5.040)
        #expect(report.complete)
        #expect(report.rms == 0.0740)
        #expect(report.peak == 0.5078)
        #expect(report.outsideRange == 0)
        #expect(report.synthesizeSeconds == 2.478)
        #expect(report.wavBytes == 241_964)
    }

    @Test("A report missing a line is not a summary, and half one is no number")
    func missingLineIsNotAParse() {
        let missingWav = Self.macReport.split(separator: "\n")
            .filter { !$0.hasPrefix("wav ") }.joined(separator: "\n")
        #expect(SpeechReport.parse(missingWav) == nil)
        #expect(SpeechReport.parse("") == nil)
        // Only some of the lines are there, so there is no summary to take.
        #expect(SpeechReport.parse("audio          0 samples, 0.000 s, complete false") == nil)
    }

    @Test("Without --speak nothing is asked for, whatever else was passed")
    func absent() {
        #expect(SpeechArguments([]) == .absent)
        #expect(SpeechArguments(["--tab", "Deploy", "--run", "s1"]) == .absent)
    }

    @Test("A request must name a run and a sentence")
    func names() {
        #expect(SpeechArguments(["--speak"]) == .invalid("--speak needs --run <name>"))
        #expect(SpeechArguments(["--speak", "--run", "s1"]) == .invalid("--speak needs --text <sentence>"))
        #expect(SpeechArguments(["--speak", "--run", "s1", "--text", "hi", "--seed", "abc"])
            == .invalid("--seed takes a whole number"))
        for bad in ["S1", "../escape", "a/b", "a b", String(repeating: "a", count: 65)] {
            #expect(SpeechArguments(["--speak", "--run", bad, "--text", "hi"]) == .invalid(Self.shapeMessage))
        }
        #expect(SpeechArguments(["--speak", "--run", "s1", "--text", ""]) == .invalid(Self.shapeMessage))
        for bad in ["Chinese", "chinese dialect", String(repeating: "a", count: 33)] {
            #expect(SpeechArguments(["--speak", "--run", "s1", "--text", "hi", "--language", bad])
                == .invalid(Self.shapeMessage))
        }
    }

    /// What the arguments say when a name, a sentence or a language id is not
    /// the shape it takes.
    static let shapeMessage = "--run takes 1 to 64 lowercase letters, digits and dashes, and no path; "
        + "--voice and --language take a name the model's config holds, like `ono_anna` or `chinese`, up to 32 "
        + "characters; --text takes 1 to 512 characters on one line"

    @Test("A language travels with the plan, and the engine's own default is what a plan asks with")
    func language() throws {
        let plain = try #require(SpeechArguments(["--speak", "--run", "s1", "--text", "你好"]).planValue)
        #expect(plain.language == "auto")
        let chosen = try #require(SpeechArguments(["--speak", "--run", "s1", "--text", "你好",
                                                  "--language", "chinese"]).planValue)
        #expect(chosen.language == "chinese")
        #expect(chosen.request.language == "chinese")
        #expect(chosen.request.instruction == "")
    }

    @Test("The catalog is what the model's own config says, not what this app thinks")
    func catalogComesFromTheConfig() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The three tables of the checkpoint the phone holds, as its own
        // config.json writes them. No list here: the app reads them.
        let config = """
        {"talker_config": {
          "spk_id": {"serena": 3066, "vivian": 3065, "uncle_fu": 3010, "ryan": 3061, "aiden": 2861,
                     "ono_anna": 2873, "sohee": 2864, "eric": 2875, "dylan": 2878},
          "codec_language_id": {"chinese": 2055, "english": 2050, "german": 2053, "italian": 2070,
                     "portuguese": 2071, "spanish": 2054, "japanese": 2058, "korean": 2064,
                     "french": 2061, "russian": 2069, "beijing_dialect": 2074, "sichuan_dialect": 2062},
          "spk_is_dialect": {"serena": false, "vivian": false, "uncle_fu": false, "ryan": false,
                     "aiden": false, "ono_anna": false, "sohee": false, "eric": "sichuan_dialect",
                     "dylan": "beijing_dialect"}
        }}
        """
        let folder = scratch.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(config.utf8).write(to: folder.appendingPathComponent(SpeechCatalog.fileName))

        let catalog = try #require(SpeechCatalog.read(folder: folder))
        #expect(catalog.voices.map(\.id) == ["aiden", "dylan", "eric", "ono_anna", "ryan",
                                            "serena", "sohee", "uncle_fu", "vivian"])
        // `auto` first, then the languages the engine admits. `eric` and `dylan`
        // speak a dialect, and the engine refuses a dialect asked for by name.
        #expect(catalog.languages == ["auto", "chinese", "english", "french", "german", "italian",
                                      "japanese", "korean", "portuguese", "russian", "spanish"])
        #expect(catalog.voices.first { $0.id == "eric" }?.dialect == "sichuan_dialect")
        #expect(catalog.voices.first { $0.id == "dylan" }?.dialect == "beijing_dialect")
        #expect(catalog.voices.first { $0.id == "ryan" }?.dialect == nil)
        #expect(catalog.firstVoice?.id == "aiden")
    }

    @Test("A config with no voice table is no catalog, so no voice is offered")
    func noCatalogWithoutVoices() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = scratch.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(SpeechCatalog.read(folder: folder) == nil)
        try Data(#"{"talker_config": {"codec_language_id": {"chinese": 2055}}}"#.utf8)
            .write(to: folder.appendingPathComponent(SpeechCatalog.fileName))
        #expect(SpeechCatalog.read(folder: folder) == nil)
    }

    @Test("A voice may hold an underscore; a run name may not")
    func voiceAndRunNameAreDifferentShapes() throws {
        // `ono_anna` and `uncle_fu` are voices of the checkpoint, and a voice is
        // passed on to the engine as it stands. A run name is a file name, so it
        // takes the narrower shape.
        let plan = try #require(SpeechPlan(name: "s1", text: "hi", voice: "ono_anna"))
        #expect(plan.request.voice == "ono_anna")
        #expect(SpeechPlan(name: "ono_anna", text: "hi") == nil)
        #expect(SpeechCatalog.isConfigName("uncle_fu"))
        #expect(!SpeechCatalog.isConfigName("Berlin"))
        #expect(!SpeechCatalog.isConfigName("a b"))
        #expect(!SpeechCatalog.isConfigName(String(repeating: "a", count: 33)))
    }

    @Test("A run the app starts is named in UTC, and never takes another run's name")
    func naming() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The second the phone run's report was written, 2026-12-15T09:15:28Z.
        let date = Date(timeIntervalSince1970: 1_797_326_128)
        #expect(AudioNaming.stamp(at: date) == "speak-20261215-091528")
        #expect(AudioNaming.stamp(at: date, source: .record) == "record-20261215-091528")
        #expect(LaunchName.isValid(AudioNaming.stamp(at: date, source: .record)))
        #expect(AudioNaming.available(in: scratch, at: date) == "speak-20261215-091528")
        try Data("a first run".utf8).write(to: scratch.appendingPathComponent("speak-20261215-091528.report.txt"))
        #expect(AudioNaming.available(in: scratch, at: date) == "speak-20261215-091528-2")
        try Data("its wav".utf8).write(to: scratch.appendingPathComponent("speak-20261215-091528-2.wav"))
        #expect(AudioNaming.available(in: scratch, at: date) == "speak-20261215-091528-3")

        // A take of the same second is named by its own producer, and it never
        // writes over a file the Speak tab left in the folder they share.
        #expect(AudioNaming.available(in: scratch, source: .record, at: date) == "record-20261215-091528")
        try Data("a first take".utf8).write(to: scratch.appendingPathComponent("record-20261215-091528.wav"))
        #expect(AudioNaming.available(in: scratch, source: .record, at: date) == "record-20261215-091528-2")
    }

    @Test("A sentence and a voice become the engine's request")
    func plan() throws {
        let plain = try #require(SpeechArguments(["--speak", "--run", "s1", "--text", "你好"]).planValue)
        #expect(plain.voice == "ryan")
        #expect(plain.seed == 1234)
        // The contract's own defaults, which the Mac runner asks with too.
        #expect(plain.request.language == "auto")
        #expect(plain.request.instruction == "")
        #expect(plain.request.text == "你好")

        let chosen = try #require(SpeechArguments(["--speak", "--run", "s1", "--text", "hi",
                                                  "--voice", "serena", "--seed", "7"]).planValue)
        #expect(chosen.voice == "serena")
        #expect(chosen.seed == 7)
        // A sentence is one line: a report line holding two would be two fields.
        #expect(SpeechPlan(name: "s1", text: "hi\nsecond line") == nil)
    }

    @Test("A run writes the report, checks the WAV on disk, and ends with a status line")
    func runWritesReportAndChecksTheWav() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let entry = ModelManifest.qwen3TTS
        let store = try Self.placedStore(entry, in: scratch)

        let engine = SpeechScriptedEngine()
        engine.lines = Self.macReport.split(separator: "\n").map(String.init)
        engine.wavBytes = 241_964
        let plan = try #require(SpeechPlan(name: "s1", text: "你好"))
        let run = SpeechRun(engine: engine, store: store, entry: entry, plan: plan,
                            directory: scratch.appendingPathComponent("Speech"))

        let result = await run.run()
        #expect(result.status == .done)
        #expect(result.status.reason == nil)
        #expect(result.speech?.samples == 120_960)
        let report = try String(contentsOf: result.reportURL, encoding: .utf8)
        #expect(report.contains("# name\ts1"))
        // The app's header comes first and the status line comes last, with the
        // engine's own lines between them.
        #expect(String(report.split(separator: "\n").last ?? "") == "status\tdone")
        #expect(report.contains("speech\tsample_rate_hz\t24000\tcontract_hz\t24000"))
        #expect(report.contains("wav\tfile\ts1.wav\tbytes_report\t241964\tbytes_on_disk\t241964"))
        try #expect(Data(contentsOf: result.wavURL).count == 241_964)
    }

    @Test("An engine that fails is reported in its own words, and no WAV is counted")
    func runReportsTheEngineFailure() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try Self.placedStore(ModelManifest.qwen3TTS, in: scratch)
        let engine = SpeechScriptedEngine()
        engine.code = 1
        engine.lines = ["APXINF FAILED: tts produced no audible samples", "done"]
        let plan = try #require(SpeechPlan(name: "s2", text: "hi"))
        let run = SpeechRun(engine: engine, store: store, entry: ModelManifest.qwen3TTS, plan: plan,
                            directory: scratch.appendingPathComponent("Speech"))

        let result = await run.run()
        #expect(result.status == .failed("tts produced no audible samples"))
        #expect(result.status.reason == "tts produced no audible samples")
        #expect(result.speech == nil)
        let report = try String(contentsOf: result.reportURL, encoding: .utf8)
        #expect(report.hasSuffix("status\tfailed\ttts produced no audible samples\n"))
    }

    @Test("A WAV whose size is not what the engine reported fails the run")
    func runRefusesAWavThatDoesNotMatch() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try Self.placedStore(ModelManifest.qwen3TTS, in: scratch)
        let engine = SpeechScriptedEngine()
        engine.lines = Self.macReport.split(separator: "\n").map(String.init)
        engine.wavBytes = 120_000
        let plan = try #require(SpeechPlan(name: "s3", text: "hi"))
        let run = SpeechRun(engine: engine, store: store, entry: ModelManifest.qwen3TTS, plan: plan,
                            directory: scratch.appendingPathComponent("Speech"))

        let result = await run.run()
        #expect(result.status == .failed("the WAV file is 120000; the engine reported 241964 bytes"))
        #expect(result.speech?.wavBytes == 241_964)
    }

    @Test("A run of a model that is not placed writes its status and speaks nothing")
    func runWithoutAPlacement() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        let engine = SpeechScriptedEngine()
        let plan = try #require(SpeechPlan(name: "s4", text: "hi"))
        let run = SpeechRun(engine: engine, store: store, entry: ModelManifest.qwen3TTS, plan: plan,
                            directory: scratch.appendingPathComponent("Speech"))

        let result = await run.run()
        #expect(result.status == .notPlaced)
        #expect(!engine.spoke)
        #expect((try String(contentsOf: result.reportURL, encoding: .utf8)).hasSuffix("status\tnot-placed\n"))
    }

    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The entry on disk, with a receipt, so a run can get past the placement
    /// check. A path that names a folder gets that folder made.
    private static func placedStore(_ entry: ModelEntry, in scratch: URL) throws -> ModelStore {
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        try FileManager.default.createDirectory(at: store.home(entry), withIntermediateDirectories: true)
        for file in entry.files {
            try FileManager.default.createDirectory(at: store.fileURL(entry, file).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("x".utf8).write(to: store.fileURL(entry, file))
        }
        try JSONEncoder().encode(PlacementReceipt(modelId: entry.id, verifiedAt: "2026-12-15T00:00:00Z", files: []))
            .write(to: store.receiptURL(entry))
        return store
    }
}

extension SpeechArguments {
    /// The plan when this is one, for a test to unwrap.
    var planValue: SpeechPlan? {
        if case .plan(let plan) = self { return plan }
        return nil
    }
}

/// An engine that answers a speech call from what the test tells it, and writes
/// the same two files the library writes.
private final class SpeechScriptedEngine: ApxEngine, @unchecked Sendable {
    var code: Int32 = 0
    var lines: [String] = []
    var wavBytes = 0
    private(set) var spoke = false

    func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32 {
        spoke = true
        let handle = try FileHandle(forWritingTo: report)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        try Data(repeating: 0, count: wavBytes).write(to: wav)
        return code
    }

    func buildInfo() -> String? { "engine test\tfingerprint" }
    func open(model: URL, tokenizer: URL) async throws -> EngineOpenInfo { throw EngineError.unavailable }
    func send(_ text: String, maxTokens: Int,
              onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats { throw EngineError.unavailable }
    func reroll(_ text: String?, maxTokens: Int,
                onPiece: @escaping @Sendable (StreamPiece) -> Void) async throws -> TurnStats { throw EngineError.unavailable }
    func stop() {}
    func setThinking(_ on: Bool) {}
    func reset() {}
    func turnCount() async throws -> Int { 0 }
    func lastTokenIds() async throws -> [UInt32] { [] }
    func lastPromptIds() async throws -> [UInt32] { [] }
    func bench(arm: DecodeArm, promptIds: [UInt32], tokens: Int, engineTiming: Bool) async throws -> BenchRun {
        throw EngineError.unavailable
    }
    func transcribe(_ request: TranscriptionRequest, model: URL, text: URL,
                    report: URL) async throws -> Int32 {
        throw EngineError.refused("transcribe is not part of this script")
    }
    func close() {}
}
