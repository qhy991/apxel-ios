import AVFoundation
import Foundation
import Testing

@testable import ApxelKit

@Suite("Transcription: the request, the engine's report, and the run")
struct TranscriptionTests {
    /// The engine's report as `apxrun/src/asr.rs` writes it, with the values the
    /// reference run on the app's Speak clip produced
    /// (/tmp/s12-whisper-reference-4-facts.txt: 6.720 s,
    /// 13 tokens, the transcript `你好这句话由手机上的模型说出来` at 15 characters, 45 bytes).
    static let engineReport = """
    === Apx15B apxinf asr ===
    model          /tmp/models/whisper-large-v3-turbo-4bit
    wav            /tmp/transcribe-x.16k.wav
    language       zh
    load           1.234 s, resident 0.50 GiB
    sample rate    16000 Hz (contract 16000 Hz), 1 channel(s)
    audio          107520 samples, 6.720 s, rms 0.0250
    requested      6.720 s of the 30 s the contract accepts
    transcribe     2.000 s, 13 tokens, 6.50 tokens/s, 0.30x realtime
    complete       true
    text           45 bytes
    text value     "你好这句话由手机上的模型说出来"
    text empty     false
    token ids      13 (first 50260 last 44561)
    transcript     45 bytes -> /tmp/transcribe-x.txt
    done
    """

    static let transcript = "你好这句话由手机上的模型说出来"

    @Test func incompleteCommandRetriesOnceWithAllSpeechPreserved() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let entry = ModelManifest.whisperLargeV3Turbo
        let store = try Self.placedStore(entry, in: scratch)
        let source = scratch.appendingPathComponent("voice.wav")
        try Self.writeWav(samples: Self.tone(frames: 16000, rate: 16000), rate: 16000).write(to: source)
        let plan = try #require(TranscriptionPlan(name: "voice", wav: source))
        let engine = TranscriptionScriptedEngine()
        engine.lines = Self.engineReport.replacingOccurrences(of: "complete       true", with: "complete       false")
            .split(separator: "\n").map(String.init)
        engine.transcriptText = Self.transcript
        let run = TranscriptionRun(engine: engine, store: store, entry: entry, plan: plan, directory: scratch)
        let heard = try await run.voiceCommand(constrained: { false }, emptyMessage: "")
        #expect(heard.needsReview && !heard.complete && heard.original == nil)
        #expect(engine.attempts == 2)
        let first = try AVAudioFile(forReading: scratch.appendingPathComponent("voice.16k.wav"))
        let second = try AVAudioFile(forReading: #require(engine.lastRequest?.wav))
        #expect(second.length == first.length + 3200)
        let before = try AudioResample.monoSamples(first, limit: 20000)
        let after = try AudioResample.monoSamples(second, limit: 20000)
        #expect(after == Data(count: 3200 * MemoryLayout<Float>.stride) + before)
    }

    @Test("The engine's report is read back field by field")
    func readsTheEngineReport() throws {
        let report = try #require(TranscriptionReport.parse(Self.engineReport))
        #expect(report.language == "zh")
        #expect(report.sampleRateHz == 16_000)
        #expect(report.contractSampleRateHz == 16_000)
        #expect(report.channels == 1)
        #expect(report.samples == 107_520)
        #expect(report.seconds == 6.720)
        #expect(report.rms == 0.0250)
        #expect(report.requestedSeconds == 6.720)
        #expect(report.contractMaxSeconds == 30.0)
        #expect(report.transcribeSeconds == 2.000)
        #expect(report.tokens == 13)
        #expect(report.tokensPerSecond == 6.50)
        #expect(report.realtimeFactor == 0.30)
        #expect(report.complete)
        #expect(report.textBytes == 45)
        #expect(report.transcriptBytes == 45)
    }

    @Test("A report missing a line is not a summary, and half one is no number")
    func missingLineIsNotAParse() {
        let missingTranscript = Self.engineReport.split(separator: "\n")
            .filter { !$0.hasPrefix("transcript ") }.joined(separator: "\n")
        #expect(TranscriptionReport.parse(missingTranscript) == nil)
        #expect(TranscriptionReport.parse("") == nil)
        // Only some of the lines are there, so there is no summary to take.
        #expect(TranscriptionReport.parse("audio          0 samples, 0.000 s, rms 0.0000") == nil)
        // The `text value` line is not read: the transcript comes from its file.
        #expect(TranscriptionReport.parse("text value     \"hello\"\ntext empty     false") == nil)
    }

    @Test("Without --transcribe nothing is asked for, whatever else was passed")
    func absent() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        #expect(TranscriptionArguments([], in: scratch) == .absent)
        #expect(TranscriptionArguments(["--tab", "Transcribe", "--run", "t1"], in: scratch) == .absent)
    }

    @Test("A request must name a run and one input: an audio run's WAV, or a take")
    func names() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        #expect(TranscriptionArguments(["--transcribe"], in: scratch)
            == .invalid("--transcribe needs --run <name>"))
        #expect(TranscriptionArguments(["--transcribe", "--run", "t1"], in: scratch)
            == .invalid("--transcribe needs --wav <name> or --record <seconds>"))
        for bad in ["S1", "../escape", "a/b", "a b", "x.wav", String(repeating: "a", count: 65)] {
            #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--wav", bad], in: scratch)
                == .invalid(TranscriptionArguments.shapeMessage))
        }
        for bad in ["Chinese", "klingon", "a b", ""] {
            #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--wav", "speak-1",
                                           "--language", bad], in: scratch)
                == .invalid(TranscriptionArguments.shapeMessage))
        }
        // A good launch names the audio run, whose WAV is read from the folder
        // the app writes its audio into, and carries the language it was asked in.
        let plan = try #require(TranscriptionArguments(["--transcribe", "--run", "t1",
                                                        "--wav", "speak-20261215-091528",
                                                        "--language", "zh"], in: scratch).planValue)
        #expect(plan.name == "t1")
        #expect(plan.language == "zh")
        #expect(plan.wav == scratch.appendingPathComponent("speak-20261215-091528.wav"))
    }

    @Test("A launch that asks for a take carries its run name, its seconds and its language")
    func recordingArguments() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The take's own file name is not in the arguments: the app picks one
        // when it starts recording, so the case carries what is known here.
        #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--record", "6"], in: scratch)
            == .recording(name: "t1", seconds: 6, language: "auto"))
        #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--record", "30",
                                       "--language", "zh"], in: scratch)
            == .recording(name: "t1", seconds: 30, language: "zh"))

        // The three refusals: two inputs, a length the family cannot read, and
        // a name or a language of the wrong shape.
        #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--wav", "speak-1",
                                       "--record", "6"], in: scratch)
            == .invalid("--transcribe takes one input: --wav <name> or --record <seconds>"))
        for bad in ["0", "31", "-1", "1.5", "six", "", " 6"] {
            #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--record", bad], in: scratch)
                == .invalid(TranscriptionArguments.shapeMessage))
        }
        #expect(TranscriptionArguments(["--transcribe", "--run", "T1", "--record", "6"], in: scratch)
            == .invalid(TranscriptionArguments.shapeMessage))
        #expect(TranscriptionArguments(["--transcribe", "--run", "t1", "--record", "6",
                                       "--language", "klingon"], in: scratch)
            == .invalid(TranscriptionArguments.shapeMessage))
    }

    @Test("A take may run only as long as the family reads audio")
    func recordingPlanRange() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        #expect(RecordingPlan.longestSeconds == 30)
        #expect(RecordingPlan.accepts(1))
        #expect(RecordingPlan.accepts(RecordingPlan.longestSeconds))
        #expect(!RecordingPlan.accepts(0))
        #expect(!RecordingPlan.accepts(RecordingPlan.longestSeconds + 1))

        let plan = try #require(RecordingPlan(name: "record-20261216-101500", seconds: 6, in: scratch))
        #expect(plan.name == "record-20261216-101500")
        #expect(plan.seconds == 6)
        #expect(plan.url == scratch.appendingPathComponent("record-20261216-101500.wav"))
        #expect(RecordingPlan(name: "record-1", seconds: 0, in: scratch) == nil)
        #expect(RecordingPlan(name: "record-1", seconds: 31, in: scratch) == nil)
        #expect(RecordingPlan(name: "Record 1", seconds: 6, in: scratch) == nil)
    }

    @Test("The language list is the family's own, and the detect hint is not one of its codes")
    func languages() {
        // The family's order, copied from the reference's `language order` line.
        let facts = "en zh de es ru ko fr ja pt tr pl ca nl ar sv it id hi fi vi he uk el ms cs ro da hu ta no th ur "
            + "hr bg lt la mi ml cy sk te fa lv bn sr az sl kn et mk br eu is hy ne mn bs kk sq sw gl mr pa si km sn yo "
            + "so af oc ka be tg sd gu am yi lo uz fo ht ps tk nn mt sa lb my bo tl mg as tt haw ln ha ba jw su yue"
        #expect(TranscriptionLanguages.codes == facts.split(separator: " ").map(String.init))
        #expect(TranscriptionLanguages.codes.count == 100)
        #expect(TranscriptionLanguages.codes.first == "en")
        #expect(TranscriptionLanguages.codes.last == "yue")
        #expect(TranscriptionLanguages.requestable.first == "auto")
        #expect(TranscriptionLanguages.requestable.count == 101)
        #expect(TranscriptionLanguages.isHint("auto"))
        #expect(TranscriptionLanguages.isHint("zh"))
        #expect(!TranscriptionLanguages.isHint("klingon"))
        #expect(!TranscriptionLanguages.isHint("auto "))
        #expect(!TranscriptionLanguages.isHint(""))
    }

    @Test("A run the app starts is named in UTC, and never takes another run's name")
    func naming() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The second the phone run's report was written, 2026-12-15T09:15:28Z.
        let date = Date(timeIntervalSince1970: 1_797_326_128)
        #expect(TranscriptionNaming.stamp(at: date) == "transcribe-20261215-091528")
        #expect(LaunchName.isValid(TranscriptionNaming.stamp(at: date)))
        #expect(TranscriptionNaming.available(in: scratch, at: date) == "transcribe-20261215-091528")
        try Data("a first report".utf8)
            .write(to: scratch.appendingPathComponent("transcribe-20261215-091528.report.txt"))
        #expect(TranscriptionNaming.available(in: scratch, at: date) == "transcribe-20261215-091528-2")
        try Data("its transcript".utf8)
            .write(to: scratch.appendingPathComponent("transcribe-20261215-091528-2.txt"))
        #expect(TranscriptionNaming.available(in: scratch, at: date) == "transcribe-20261215-091528-3")
        try Data("its 16 kHz input".utf8)
            .write(to: scratch.appendingPathComponent("transcribe-20261215-091528-3.16k.wav"))
        #expect(TranscriptionNaming.available(in: scratch, at: date) == "transcribe-20261215-091528-4")
    }

    @Test("A plan names the audio and the language, and the detect hint reaches the engine empty")
    func plan() throws {
        let wav = URL(fileURLWithPath: "/tmp/speak-20261215-091528.wav")
        let plain = try #require(TranscriptionPlan(name: "transcribe-20261215-091528", wav: wav))
        #expect(plain.language == "auto")
        // The family reads an empty hint as detect, not as a language named `auto`.
        #expect(plain.request(audio: wav).wav == wav)
        #expect(plain.request(audio: wav).language == "")
        let chosen = try #require(TranscriptionPlan(name: "t1", wav: wav, language: "zh"))
        #expect(chosen.language == "zh")
        #expect(chosen.request(audio: wav).language == "zh")
        #expect(TranscriptionPlan(name: "T1", wav: wav) == nil)
        #expect(TranscriptionPlan(name: "t1", wav: wav, language: "klingon") == nil)
    }

    @Test("A run writes the report, reads the transcript back, and ends with a status line")
    func runWritesReportAndReadsTheTranscript() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let entry = ModelManifest.whisperLargeV3Turbo
        let store = try Self.placedStore(entry, in: scratch)
        let input = scratch.appendingPathComponent("speak-20261215-091528.wav")
        try Self.writeWav(samples: Self.tone(frames: 1_200, rate: 24_000), rate: 24_000).write(to: input)

        let engine = TranscriptionScriptedEngine()
        engine.lines = Self.engineReport.split(separator: "\n").map(String.init)
        engine.transcriptText = Self.transcript
        let plan = try #require(TranscriptionPlan(name: "transcribe-20261215-091528", wav: input))
        let run = TranscriptionRun(engine: engine, store: store, entry: entry, plan: plan,
                                   directory: scratch.appendingPathComponent("Transcripts"))

        let result = await run.run()
        #expect(result.status == .done)
        #expect(result.status.reason == nil)
        #expect(result.text == Self.transcript)
        #expect(result.report?.language == "zh")
        #expect(result.report?.samples == 107_520)
        #expect(engine.transcribed)

        let report = try String(contentsOf: result.reportURL, encoding: .utf8)
        #expect(report.contains("# name\ttranscribe-20261215-091528\tlanguage\tauto"))
        #expect(String(report.split(separator: "\n").last ?? "") == "status\tdone")
        #expect(report.contains("transcription\tlanguage\tzh\tsample_rate_hz\t16000"))
        #expect(report.contains("text\tfile\ttranscribe-20261215-091528.txt\tbytes_report\t45\tbytes_on_disk\t45"))
        // The resampled input the engine read: 16 kHz mono, written by the app.
        #expect(FileManager.default.fileExists(atPath: result.audioURL.path))
        let resampled = try Data(contentsOf: result.audioURL)
        let header = try #require(Self.header(resampled))
        #expect(header.rate == 16_000)
        #expect(header.channels == 1)
        #expect(header.bits == 16)
        // The engine is asked about that copy, never about the 24 kHz file the
        // plan names: the family refuses anything but 16 kHz, and a request that
        // names the original is one the phone answered with a refusal.
        #expect(engine.lastRequest?.wav == result.audioURL)
        #expect(engine.lastRequest?.wav != input)
    }

    @Test("An engine that fails is reported in its own words, and no transcript is counted")
    func runReportsTheEngineFailure() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try Self.placedStore(ModelManifest.whisperLargeV3Turbo, in: scratch)
        let input = scratch.appendingPathComponent("speak-1.wav")
        try Self.writeWav(samples: Self.tone(frames: 1_200, rate: 24_000), rate: 24_000).write(to: input)
        let engine = TranscriptionScriptedEngine()
        engine.code = 1
        engine.lines = ["APXINF FAILED: the WAV is 24000 Hz but this family accepts only 16000 Hz; "
            + "resample before calling", "done"]
        let plan = try #require(TranscriptionPlan(name: "transcribe-1", wav: input))
        let run = TranscriptionRun(engine: engine, store: store, entry: ModelManifest.whisperLargeV3Turbo,
                                   plan: plan, directory: scratch.appendingPathComponent("Transcripts"))

        let result = await run.run()
        #expect(result.status == .failed("the WAV is 24000 Hz but this family accepts only 16000 Hz; "
            + "resample before calling"))
        #expect(result.status.reason?.contains("16000 Hz") == true)
        #expect(result.text == nil)
        #expect(result.report == nil)
        let report = try String(contentsOf: result.reportURL, encoding: .utf8)
        #expect(report.hasSuffix("status\tfailed\tthe WAV is 24000 Hz but this family accepts only 16000 Hz; "
            + "resample before calling\n"))
        // The refusal is the engine's own, about the copy it was handed: the input
        // this plan names is the 24 kHz file the engine never sees.
        #expect(engine.lastRequest?.wav == result.audioURL)
        #expect(engine.lastRequest?.wav != input)
    }

    @Test("Each failure the entry point can name reaches the app as its own sentence")
    func everyFailurePath() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try Self.placedStore(ModelManifest.whisperLargeV3Turbo, in: scratch)
        let input = scratch.appendingPathComponent("speak-1.wav")
        try Self.writeWav(samples: Self.tone(frames: 1_200, rate: 24_000), rate: 24_000).write(to: input)

        // The entry point writes its reason after `APXINF FAILED: `; the app shows
        // that sentence as it stands, whatever it names.
        for reason in ["the WAV holds 2 channels; this family takes mono",
                       "asr produced no text for audio that is not silent",
                       "Whisper has no language `klingon`",
                       "cannot read /tmp/speak-1.16k.wav: No such file or directory"] {
            let engine = TranscriptionScriptedEngine()
            engine.code = 1
            engine.lines = ["APXINF FAILED: \(reason)", "done"]
            let plan = try #require(TranscriptionPlan(name: "transcribe-1", wav: input))
            let run = TranscriptionRun(engine: engine, store: store, entry: ModelManifest.whisperLargeV3Turbo,
                                       plan: plan, directory: scratch.appendingPathComponent("Transcripts"))
            let result = await run.run()
            #expect(result.status == .failed(reason))
        }

        // A panic is the engine's own line, not a sentence of its own.
        let panic = TranscriptionScriptedEngine()
        panic.code = 1
        panic.lines = ["APXINF PANICKED", "done"]
        let plan = try #require(TranscriptionPlan(name: "transcribe-2", wav: input))
        let run = TranscriptionRun(engine: panic, store: store, entry: ModelManifest.whisperLargeV3Turbo,
                                   plan: plan, directory: scratch.appendingPathComponent("Transcripts"))
        let result = await run.run()
        #expect(result.status == .failed("the engine returned 1 and reported a panic"))

        // A bad-argument return carries no reason line, so the app says the code.
        let badArguments = TranscriptionScriptedEngine()
        badArguments.code = 2
        badArguments.lines = []
        let second = try #require(TranscriptionPlan(name: "transcribe-3", wav: input))
        let badRun = TranscriptionRun(engine: badArguments, store: store,
                                      entry: ModelManifest.whisperLargeV3Turbo, plan: second,
                                      directory: scratch.appendingPathComponent("Transcripts"))
        let badResult = await badRun.run()
        #expect(badResult.status == .failed("the engine returned 2"))
    }

    @Test("A transcript whose size is not what the engine reported fails the run")
    func runRefusesATranscriptThatDoesNotMatch() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try Self.placedStore(ModelManifest.whisperLargeV3Turbo, in: scratch)
        let input = scratch.appendingPathComponent("speak-1.wav")
        try Self.writeWav(samples: Self.tone(frames: 1_200, rate: 24_000), rate: 24_000).write(to: input)
        let engine = TranscriptionScriptedEngine()
        engine.lines = Self.engineReport.split(separator: "\n").map(String.init)
        // A transcript shorter than the report's own count: the file and the
        // report disagree, so the run is not one to be counted.
        engine.transcriptText = "hello"
        let plan = try #require(TranscriptionPlan(name: "transcribe-1", wav: input))
        let run = TranscriptionRun(engine: engine, store: store, entry: ModelManifest.whisperLargeV3Turbo,
                                   plan: plan, directory: scratch.appendingPathComponent("Transcripts"))

        let result = await run.run()
        #expect(result.status == .failed("the transcript file is 5; the engine reported 45 bytes"))
        #expect(result.report?.transcriptBytes == 45)
        #expect(result.text == nil)
    }

    @Test("A run of a model that is not placed writes its status and reads nothing")
    func runWithoutAPlacement() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        let engine = TranscriptionScriptedEngine()
        let plan = try #require(TranscriptionPlan(name: "transcribe-1",
                                                  wav: scratch.appendingPathComponent("speak-1.wav")))
        let run = TranscriptionRun(engine: engine, store: store, entry: ModelManifest.whisperLargeV3Turbo,
                                   plan: plan, directory: scratch.appendingPathComponent("Transcripts"))

        let result = await run.run()
        #expect(result.status == .notPlaced)
        #expect(!engine.transcribed)
        #expect(!FileManager.default.fileExists(atPath: result.audioURL.path))
        #expect((try String(contentsOf: result.reportURL, encoding: .utf8)).hasSuffix("status\tnot-placed\n"))
    }

    @Test("The WAV files of both producers are listed newest first")
    func listsWavFilesOfBothProducers() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        for name in ["speak-20261215-091528", "speak-20261215-091749", "speak-20261215-091528-2",
                     "record-20261215-091528", "record-20261216-101500"] {
            try Data("x".utf8).write(to: scratch.appendingPathComponent("\(name).wav"))
        }
        try Data("not audio".utf8).write(to: scratch.appendingPathComponent("speak-20261215-091528.report.txt"))
        // A file the app did not name carries no stamp, so it is listed, and it
        // is listed last: a page that calls its listing newest first must not
        // head it with a name it cannot date.
        try Data("x".utf8).write(to: scratch.appendingPathComponent("s10-speech-run-1.wav"))
        // The two sources share the folder and sort by the time they carry, not
        // by the letters of their prefix. A Speak file and a take of the same
        // second and run fall back to the stem, so the order stays total.
        let listed = SpeechRun.wavFiles(in: scratch)
        #expect(listed.map(\.lastPathComponent)
            == ["record-20261216-101500.wav", "speak-20261215-091749.wav", "speak-20261215-091528-2.wav",
                "speak-20261215-091528.wav", "record-20261215-091528.wav", "s10-speech-run-1.wav"])

        // A name read back is the stamp it carries and its run number of that
        // second, without the prefix of the producer that wrote it. The stamp
        // ends in six digits of its own, so it is not one.
        let second = try #require(AudioNaming.parse("speak-20261215-091528-2"))
        #expect(second.stamp == "20261215-091528")
        #expect(second.run == 2)
        #expect(AudioNaming.parse("speak-20261215-091528")?.run == 1)
        let take = try #require(AudioNaming.parse("record-20261216-101500"))
        #expect(take.stamp == "20261216-101500")
        #expect(take.run == 1)
        #expect(AudioNaming.parse("record-20261216-101500-2")?.run == 2)
        #expect(AudioNaming.parse("speak-20261215-091528-2-chorus") == nil)
        #expect(AudioNaming.parse("recording-1") == nil)
        #expect(AudioNaming.parse("20261215-091528") == nil)
    }

    @Test("A take at the phone's own rate is read as 16 kHz mono, and the take is what the report names")
    func runReadsATakeAsMono16k() async throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let entry = ModelManifest.whisperLargeV3Turbo
        let store = try Self.placedStore(entry, in: scratch)
        // The phone's session rate, which is what the microphone writes.
        let take = try #require(RecordingPlan(name: "record-20261216-101500", seconds: 1, in: scratch))
        try Self.writeWav(samples: Self.tone(frames: 48_000, rate: 48_000), rate: 48_000).write(to: take.url)

        let engine = TranscriptionScriptedEngine()
        engine.lines = Self.engineReport.split(separator: "\n").map(String.init)
        engine.transcriptText = Self.transcript
        let plan = try #require(TranscriptionPlan(name: "transcribe-20261216-101500", wav: take.url))
        let run = TranscriptionRun(engine: engine, store: store, entry: entry, plan: plan,
                                   directory: scratch.appendingPathComponent("Transcripts"))

        let result = await run.run()
        #expect(result.status == .done)
        let header = try #require(Self.header(try Data(contentsOf: result.audioURL)))
        #expect(header.rate == 16_000)
        #expect(header.channels == 1)
        #expect(header.bits == 16)
        // A second of 48 kHz audio is a second at 16 kHz, less the frames the
        // converter's filter costs at each end.
        #expect(abs(header.frames - 16_000) < 800, "frames \(header.frames)")
        // The engine is asked about the copy, never about the take itself.
        #expect(engine.lastRequest?.wav == result.audioURL)
        #expect(engine.lastRequest?.wav != take.url)
        // The report names the take, which is how a script learns the file to pull.
        let report = try String(contentsOf: result.reportURL, encoding: .utf8)
        #expect(report.contains("# name\ttranscribe-20261216-101500\tlanguage\tauto\twav\trecord-20261216-101500.wav"))
    }

    @Test("The audio is resampled to 16 kHz mono 16-bit, and the audio survives the rate change")
    func resampleToMono16k() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("speak.wav")
        let output = scratch.appendingPathComponent("speak.16k.wav")
        let samples = Self.tone(frames: 24_000, rate: 24_000)
        try Self.writeWav(samples: samples, rate: 24_000).write(to: input)

        try AudioResample.toMono16k(source: input, destination: output)

        let data = try Data(contentsOf: output)
        let header = try #require(Self.header(data))
        #expect(header.format == 1)
        #expect(header.channels == 1)
        #expect(header.rate == 16_000)
        #expect(header.bits == 16)
        // A second at 24 kHz is two thirds of a second at 16 kHz; the converter's
        // filter costs a few frames at each end, so the count is within a little.
        #expect(abs(header.frames - 16_000) < 800, "frames \(header.frames)")
        // The tone is unchanged in level, so a RMS that moved would be a bug in
        // the scaling, not the rate.
        let inputRms = Self.rms(samples)
        let outputRms = Self.rms(Self.samples(of: data))
        #expect(abs(inputRms - outputRms) < inputRms * 0.1,
                "rms \(inputRms) -> \(outputRms)")
    }

    @Test("In-memory Omni audio matches the 16 kHz PCM path and respects the frame limit")
    func inMemoryAudio() throws {
        let scratch = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: scratch) }
        for rate in [16_000, 24_000, 48_000] {
            let input = scratch.appendingPathComponent("source.wav")
            let output = scratch.appendingPathComponent("result.wav")
            try Self.writeWav(samples: Self.tone(frames: rate * 3, rate: rate), rate: rate).write(to: input)
            try AudioResample.toMono16k(source: input, destination: output)
            let samples = try Self.samples(of: Data(contentsOf: output))
            let memory = try AudioResample.monoSamples(AVAudioFile(forReading: input), limit: 48_800)
            let actual = memory.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            #expect(samples.count == actual.count)
            #expect(zip(samples, actual).allSatisfy { abs(Float($0) / 32768 - $1) < 0.0001 })
            #expect(throws: AudioResampleError.self) {
                try AudioResample.monoSamples(AVAudioFile(forReading: input), limit: 1_000)
            }
        }
    }

    // MARK: - Fixtures

    private static func scratch() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("apxelkit-transcription-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// The entry on disk, with a receipt, so a run can get past the placement
    /// check.
    private static func placedStore(_ entry: ModelEntry, in scratch: URL) throws -> ModelStore {
        let store = ModelStore(root: scratch.appendingPathComponent("Models"))
        try FileManager.default.createDirectory(at: store.home(entry), withIntermediateDirectories: true)
        for file in entry.files {
            try FileManager.default.createDirectory(at: fileURL(store, entry, file).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("x".utf8).write(to: fileURL(store, entry, file))
        }
        try JSONEncoder().encode(PlacementReceipt(modelId: entry.id, verifiedAt: "2026-12-15T00:00:00Z", files: []))
            .write(to: store.receiptURL(entry))
        return store
    }

    private static func fileURL(_ store: ModelStore, _ entry: ModelEntry, _ file: ModelFile) -> URL {
        store.home(entry).appendingPathComponent(file.path)
    }

    /// A sine tone at a quarter of full scale: 16-bit samples at `rate`.
    private static func tone(frames: Int, rate: Int) -> [Int16] {
        (0 ..< frames).map { index in
            let value = sin(2 * .pi * 440 * Double(index) / Double(rate)) * 0.25
            return Int16(clamping: Int(value * 32_767))
        }
    }

    private static func rms(_ samples: [Int16]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let squares = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        return (squares / Double(samples.count)).squareRoot()
    }

    /// A 44-byte-header 16-bit PCM mono WAV, in the shape the Speak tab and the
    /// engine write.
    private static func writeWav(samples: [Int16], rate: Int) -> Data {
        var data = Data()
        func append(_ number: UInt32) { data.append(contentsOf: [
            UInt8(number & 0xff), UInt8((number >> 8) & 0xff),
            UInt8((number >> 16) & 0xff), UInt8((number >> 24) & 0xff),
        ]) }
        func append16(_ number: UInt16) { data.append(contentsOf: [
            UInt8(number & 0xff), UInt8((number >> 8) & 0xff),
        ]) }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + samples.count * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(16)
        append16(1)
        append16(1)
        append(UInt32(rate))
        append(UInt32(rate * 2))
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(samples.count * 2))
        for sample in samples {
            data.append(contentsOf: [UInt8(sample & 0xff), UInt8((sample >> 8) & 0xff)])
        }
        return data
    }

    /// The samples of a 16-bit PCM mono WAV, from its data chunk.
    private static func samples(of data: Data) -> [Int16] {
        guard let body = dataChunk(of: data) else { return [] }
        return stride(from: body.lowerBound, to: body.upperBound, by: 2).map { offset in
            Int16(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: Int16.self) })
        }
    }

    private static func dataChunk(of data: Data) -> Range<Int>? {
        var position = 12
        while position + 8 <= data.count {
            let id = String(data: data[position ..< position + 4], encoding: .ascii) ?? ""
            let size = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self) })
            let body = position + 8
            if id == "data" { return body ..< min(body + size, data.count) }
            position = body + size + size % 2
        }
        return nil
    }

    private static func header(_ data: Data) -> (format: Int, channels: Int, rate: Int, bits: Int, frames: Int)? {
        var position = 12
        var format: (Int, Int, Int, Int)?
        var frames = 0
        while position + 8 <= data.count {
            let id = String(data: data[position ..< position + 4], encoding: .ascii) ?? ""
            let size = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: position + 4, as: UInt32.self) })
            let body = position + 8
            if id == "fmt ", size >= 16 {
                format = (
                    Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body, as: UInt16.self) }),
                    Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 2, as: UInt16.self) }),
                    Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 4, as: UInt32.self) }),
                    Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: body + 14, as: UInt16.self) })
                )
            }
            if id == "data" { frames = size / 2 }
            position = body + size + size % 2
        }
        guard let format else { return nil }
        return (format.0, format.1, format.2, format.3, frames)
    }
}

extension TranscriptionArguments {
    /// The plan when this is one, for a test to unwrap.
    var planValue: TranscriptionPlan? {
        if case .plan(let plan) = self { return plan }
        return nil
    }
}

/// An engine that answers a transcription call from what the test tells it, and
/// writes the transcript and the report the way the library writes them.
private final class TranscriptionScriptedEngine: ApxEngine, @unchecked Sendable {
    var code: Int32 = 0
    var lines: [String] = []
    var transcriptText = ""
    private(set) var attempts = 0
    private(set) var transcribed = false
    /// The request the run handed this engine, so a test can check which audio
    /// reached it rather than only that a call happened.
    private(set) var lastRequest: TranscriptionRequest?

    func transcribe(_ request: TranscriptionRequest, model: URL, text: URL, report: URL) async throws -> Int32 {
        attempts += 1
        transcribed = true
        lastRequest = request
        let handle = try FileHandle(forWritingTo: report)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        try handle.close()
        if code == 0 {
            try Data(transcriptText.utf8).write(to: text)
        }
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
    func speak(_ request: SpeechRequest, model: URL, wav: URL, report: URL) async throws -> Int32 {
        throw EngineError.refused("speak is not part of this script")
    }
    func close() {}
}
