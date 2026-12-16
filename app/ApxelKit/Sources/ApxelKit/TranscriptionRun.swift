import Darwin
import Foundation

/// One piece of audio to transcribe, and the language it is asked in.
///
/// The audio is what the app already wrote into its Speech folder, whichever
/// producer wrote it: a WAV a Speak run synthesized, or a take the microphone
/// recorded. The run resamples it to the shape the family accepts before the
/// engine sees it, so this plan names the file as it is, not a 16 kHz copy.
public struct TranscriptionPlan: Sendable, Hashable {
    /// The language a plan asks in when it does not name one: the family
    /// detects the spoken language itself.
    public static let defaultLanguage = TranscriptionLanguages.auto

    /// The file names the run writes are built from this, so it is a name, not a path.
    public let name: String
    /// The audio to transcribe, as it is on disk.
    public let wav: URL
    /// The language hint, `auto` or a code the family holds.
    public let language: String

    /// Nil when the name is not a name or the language is not one the family holds.
    public init?(name: String, wav: URL,
                 language: String = TranscriptionPlan.defaultLanguage) {
        guard LaunchName.isValid(name), TranscriptionLanguages.isHint(language) else { return nil }
        self.name = name
        self.wav = wav
        self.language = language
    }

    /// The engine's request for the audio a run hands it.
    ///
    /// The family accepts one rate and refuses anything else, so this names the
    /// 16 kHz mono copy the run wrote, never the file the plan picked: a request
    /// that names the original audio asks the engine only to refuse it.
    ///
    /// The detect hint is an empty string here: the family reads an empty hint
    /// as "detect the spoken language", not as a language named `auto`.
    public func request(audio: URL) -> TranscriptionRequest {
        TranscriptionRequest(wav: audio,
                             language: language == TranscriptionLanguages.auto ? "" : language)
    }
}

/// The transcription in a launch's arguments, or the reason it is not one.
public enum TranscriptionArguments: Sendable, Hashable {
    case absent
    case invalid(String)
    /// `--wav`: read a file the app already wrote.
    case plan(TranscriptionPlan)
    /// `--record <seconds>`: record a take first, then read it.
    case recording(name: String, seconds: Int, language: String)

    /// `--transcribe --run <name> --wav <name> | --record <seconds> [--language <code>]`.
    /// Without `--transcribe` nothing is asked for, whatever else was passed.
    ///
    /// `--wav` is the name of an audio run, the same shape a run name takes; its
    /// WAV is read from `directory`, which defaults to the folder the app writes
    /// its audio into.
    ///
    /// A take's own file name is not known here: the app picks a free
    /// `record-<stamp>` name when it starts recording. So this case carries the
    /// run name, the seconds and the language, and the view builds the
    /// `TranscriptionPlan` once the take exists.
    public init(_ arguments: [String], in directory: URL = SpeechRun.defaultDirectory()) {
        guard arguments.contains("--transcribe") else { self = .absent; return }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let name = value("--run") else {
            self = .invalid("--transcribe needs --run <name>")
            return
        }
        let language = value("--language") ?? TranscriptionPlan.defaultLanguage
        let wav = value("--wav")
        let record = value("--record")
        guard wav == nil || record == nil else {
            self = .invalid("--transcribe takes one input: --wav <name> or --record <seconds>")
            return
        }
        if let wav {
            guard LaunchName.isValid(wav) else {
                self = .invalid(Self.shapeMessage)
                return
            }
            let url = directory.appendingPathComponent("\(wav).wav")
            guard let plan = TranscriptionPlan(name: name, wav: url, language: language) else {
                self = .invalid(Self.shapeMessage)
                return
            }
            self = .plan(plan)
            return
        }
        guard let record else {
            self = .invalid("--transcribe needs --wav <name> or --record <seconds>")
            return
        }
        guard let seconds = Int(record), RecordingPlan.accepts(seconds) else {
            self = .invalid(Self.shapeMessage)
            return
        }
        guard LaunchName.isValid(name), TranscriptionLanguages.isHint(language) else {
            self = .invalid(Self.shapeMessage)
            return
        }
        self = .recording(name: name, seconds: seconds, language: language)
    }

    /// What the arguments say when a name, a language or a take's length is not
    /// the shape it takes.
    static let shapeMessage = "--run and --wav take 1 to \(LaunchName.longest) lowercase letters, "
        + "digits and dashes, and no path; --wav names an audio run without `.wav`; --record takes "
        + "whole seconds, 1 to \(RecordingPlan.longestSeconds); --language takes `auto` to detect "
        + "the spoken language, or a code the family holds, like `en` or `zh`"
}

public enum TranscriptionStatus: Sendable, Hashable {
    case done
    case notPlaced
    case failed(String)

    /// The line the report ends with. A report without one was cut off.
    public var line: String {
        switch self {
        case .done: return "status\tdone"
        case .notPlaced: return "status\tnot-placed"
        case .failed(let reason): return "status\tfailed\t\(SpeechRun.flat(reason))"
        }
    }

    /// Why the run is not done, in the engine's own words where its report has
    /// them. Nil for a run that is done.
    public var reason: String? {
        switch self {
        case .done: return nil
        case .notPlaced: return "the model is not placed"
        case .failed(let why): return why
        }
    }
}

/// What the engine's own report lines say, read back.
///
/// The family's report holds more than the transcript: the rate it accepted with
/// the contract, the audio it read, how long it asked, the decode and the token
/// count. The transcript itself is read from its own file, not from these lines.
public struct TranscriptionReport: Sendable, Hashable {
    /// The language the request asked in, `auto` or a code. The engine writes
    /// the request, not the language it detected.
    public let language: String
    public let sampleRateHz: Int
    /// The rate the family's contract promises, next to what it read.
    public let contractSampleRateHz: Int
    /// The channels the WAV held. The family takes one; the engine refuses more.
    public let channels: Int
    public let samples: Int
    public let seconds: Double
    public let rms: Double
    /// The audio the request asked for, next to the length the contract accepts.
    public let requestedSeconds: Double
    public let contractMaxSeconds: Double
    public let transcribeSeconds: Double
    public let tokens: Int
    public let tokensPerSecond: Double
    public let realtimeFactor: Double
    public let complete: Bool
    /// The transcript's byte count as the engine wrote it, and the same value
    /// again as the count of the file it wrote.
    public let textBytes: Int
    public let transcriptBytes: Int

    public init(language: String, sampleRateHz: Int, contractSampleRateHz: Int, channels: Int,
                samples: Int, seconds: Double, rms: Double, requestedSeconds: Double,
                contractMaxSeconds: Double, transcribeSeconds: Double, tokens: Int,
                tokensPerSecond: Double, realtimeFactor: Double, complete: Bool,
                textBytes: Int, transcriptBytes: Int) {
        self.language = language
        self.sampleRateHz = sampleRateHz
        self.contractSampleRateHz = contractSampleRateHz
        self.channels = channels
        self.samples = samples
        self.seconds = seconds
        self.rms = rms
        self.requestedSeconds = requestedSeconds
        self.contractMaxSeconds = contractMaxSeconds
        self.transcribeSeconds = transcribeSeconds
        self.tokens = tokens
        self.tokensPerSecond = tokensPerSecond
        self.realtimeFactor = realtimeFactor
        self.complete = complete
        self.textBytes = textBytes
        self.transcriptBytes = transcriptBytes
    }

    /// Reads the engine's lines back. Nil when one of them is missing or does
    /// not hold what it should: a report missing a line is not a summary of a
    /// transcription, and half a summary is a number from nowhere.
    public static func parse(_ text: String) -> TranscriptionReport? {
        /// The words after a line that begins with `prefix` and a space, so
        /// `text` matches the bytes line and not `text value`.
        func after(_ prefix: String) -> [String]? {
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix(prefix) else { continue }
                let rest = line.dropFirst(prefix.count)
                guard rest.first?.isWhitespace == true else { continue }
                return rest.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
            }
            return nil
        }
        func drop(_ token: String, _ suffix: Character) -> String? {
            guard token.hasSuffix(String(suffix)) else { return nil }
            return String(token.dropLast())
        }
        /// The line `text <n> bytes`: the first word `text`, the second a count,
        /// the third `bytes`, which `text value` and `text empty` never fit.
        func textBytes() -> Int? {
            for raw in text.split(separator: "\n") {
                let words = raw.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
                if words.count == 3, words[0] == "text", words[2] == "bytes", let bytes = Int(words[1]) {
                    return bytes
                }
            }
            return nil
        }

        // language       auto
        guard let language = after("language"), language.count == 1, !language[0].isEmpty else { return nil }

        // sample rate    16000 Hz (contract 16000 Hz), 1 channel(s)
        guard let rate = after("sample rate"), rate.count == 7,
              rate[1] == "Hz", rate[2] == "(contract", rate[4] == "Hz),", rate[6] == "channel(s)",
              let sampleRateHz = Int(rate[0]),
              let contract = Int(rate[3]),
              let channels = Int(rate[5]) else { return nil }

        // audio          107520 samples, 6.720 s, rms 0.0250
        guard let audio = after("audio"), audio.count == 6,
              audio[1] == "samples,", audio[3] == "s,", audio[4] == "rms",
              let samples = Int(audio[0]),
              let seconds = Double(audio[2]),
              let rms = Double(audio[5]) else { return nil }

        // requested      6.720 s of the 30 s the contract accepts
        guard let requested = after("requested"), requested.count == 9,
              requested[1] == "s", requested[3] == "the", requested[8] == "accepts",
              let requestedSeconds = Double(requested[0]),
              let contractMaxSeconds = Double(requested[4]) else { return nil }

        // transcribe     2.500 s, 13 tokens, 5.20 tokens/s, 0.37x realtime
        guard let transcribe = after("transcribe"), transcribe.count == 8,
              transcribe[1] == "s,", transcribe[3] == "tokens,", transcribe[5] == "tokens/s,",
              transcribe[7] == "realtime",
              let transcribeSeconds = Double(transcribe[0]),
              let tokens = Int(transcribe[2]),
              let tokensPerSecond = Double(transcribe[4]),
              let realtimeFactor = drop(transcribe[6], "x").flatMap(Double.init) else { return nil }

        // complete       true
        guard let complete = after("complete"), complete.count == 1, let completeValue = Bool(complete[0]) else {
            return nil
        }

        // text           36 bytes
        guard let textSize = textBytes() else { return nil }

        // transcript     36 bytes -> /path
        guard let transcript = after("transcript"), transcript.count >= 3, transcript[1] == "bytes",
              let transcriptBytes = Int(transcript[0]) else { return nil }

        return TranscriptionReport(
            language: language[0], sampleRateHz: sampleRateHz, contractSampleRateHz: contract,
            channels: channels, samples: samples, seconds: seconds, rms: rms,
            requestedSeconds: requestedSeconds, contractMaxSeconds: contractMaxSeconds,
            transcribeSeconds: transcribeSeconds, tokens: tokens, tokensPerSecond: tokensPerSecond,
            realtimeFactor: realtimeFactor, complete: completeValue,
            textBytes: textSize, transcriptBytes: transcriptBytes)
    }
}

/// One transcription request, run: the placed model reads the audio the app
/// already owns, turned to 16 kHz mono, and writes the transcript to a file.
///
/// The report, the transcript and the resampled input are written into the
/// app's Documents/Transcripts, so a script pulls them from the app's container.
/// Nothing here ends the process.
public final class TranscriptionRun: @unchecked Sendable {
    public static let formatVersion = 1

    public let plan: TranscriptionPlan
    private let engine: ApxEngine
    private let store: ModelStore
    private let entry: ModelEntry
    private let directory: URL
    private let lock = NSLock()
    private var stageStorage = "starting"

    public init(engine: ApxEngine, store: ModelStore, entry: ModelEntry,
                plan: TranscriptionPlan, directory: URL) {
        self.engine = engine
        self.store = store
        self.entry = entry
        self.plan = plan
        self.directory = directory
    }

    /// Where the app writes a transcription run: Documents/Transcripts.
    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Transcripts")
    }

    /// The name a run reads its resampled input from. The input a plan names is
    /// at the app's own rate; this is the 16 kHz mono copy it hands the engine.
    static func audioName(_ name: String) -> String { "\(name).16k.wav" }

    /// What the run is doing, for a screen to show.
    public var stage: String {
        lock.lock()
        defer { lock.unlock() }
        return stageStorage
    }

    public func run() async -> TranscriptionResult {
        await run(retry: false)
    }

    /// An assistant retry owns separate files so the first report remains intact.
    public func voiceCommand(constrained: @Sendable () -> Bool, emptyMessage: String) async throws -> VoiceCommand.Transcript {
        try Task.checkCancellation()
        let first = await run()
        try Task.checkCancellation()
        guard let text = first.text, let details = first.report, !text.isEmpty else {
            throw EngineError.refused(first.status.reason ?? emptyMessage)
        }
        let heard = VoiceCommand.Transcript(text, complete: details.complete)
        return try await heard.recovering(seconds: details.seconds, constrained: constrained()) { [self] in
            let attempt = TranscriptionRun(engine: engine, store: store, entry: entry, plan: plan,
                                           directory: directory.appendingPathComponent("retry"))
            let result = await attempt.run(retry: true)
            return VoiceCommand.Transcript(result.text ?? "", complete: result.report?.complete == true)
        }
    }

    private func run(retry: Bool) async -> TranscriptionResult {
        let reportURL = directory.appendingPathComponent("\(plan.name).report.txt")
        let textURL = directory.appendingPathComponent("\(plan.name).txt")
        let audioURL = directory.appendingPathComponent(Self.audioName(plan.name))

        func end(_ status: TranscriptionStatus, report: LineFile?,
                 reportValue: TranscriptionReport?, text: String?) -> TranscriptionResult {
            report?.append(status.line)
            report?.finish()
            setStage(status == .done ? "done" : "stopped: " + status.line)
            return TranscriptionResult(plan: plan, reportURL: reportURL, textURL: textURL,
                                       audioURL: audioURL, status: status, report: reportValue, text: text)
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return end(.failed("could not create \(directory.path): \(error.localizedDescription)"),
                       report: nil, reportValue: nil, text: nil)
        }
        guard let report = LineFile(url: reportURL) else {
            return end(.failed("could not create \(reportURL.path)"), report: nil, reportValue: nil, text: nil)
        }
        guard let clock = ProcessClock.read() else {
            return end(.failed("the kernel did not report when this process started"),
                       report: report, reportValue: nil, text: nil)
        }
        func now() -> Double { clock.milliseconds(sinceStart: ProcessClock.ticks()) }
        func fixed(_ value: Double) -> String { String(format: "%.3f", value) }

        report.append("# apxel-transcription \(Self.formatVersion)")
        report.append("# name\t\(plan.name)\tlanguage\t\(plan.language)\twav\t\(plan.wav.lastPathComponent)")
        report.append("# pid\t\(getpid())")
        report.append("# clock\tstart_epoch_s_derived\t\(fixed(Date().timeIntervalSince1970 - now() / 1000))"
            + "\tnow_ms\t\(fixed(now()))")
        for line in (engine.buildInfo() ?? "none").split(separator: "\n") {
            report.append("build\t\(SpeechRun.flat(String(line)))")
        }
        report.append("phase\t0\tstart\t\(fixed(now()))")

        setStage("checking the placed model")
        guard store.isPlaced(entry) else {
            return end(.notPlaced, report: report, reportValue: nil, text: nil)
        }
        // The engine reads a model folder, not a chat handle, so this run does
        // not open the model and two runs may follow one another.
        let model = store.home(entry)

        // The engine accepts one rate and one channel and refuses anything else,
        // so the app turns the audio it owns into what the family takes, and
        // never asks the engine to guess.
        report.append("phase\t1\tresample\t\(fixed(now()))")
        setStage("resampling the audio")
        do {
            try AudioResample.toMono16k(source: plan.wav, destination: audioURL, retry: retry)
        } catch {
            let reason = (error as? AudioResampleError)?.message ?? error.localizedDescription
            return end(.failed(reason), report: report, reportValue: nil, text: nil)
        }
        let audioBytes = (try? FileManager.default.attributesOfItem(atPath: audioURL.path))?[.size] as? NSNumber
        report.append("resampled\tfile\t\(audioURL.lastPathComponent)\tbytes\t\(field(audioBytes?.int64Value))")

        let before = ProcessCounters.read()
        report.append("phase\t2\ttranscribe\t\(fixed(now()))")
        setStage("transcribing")

        let code: Int32
        do {
            try Task.checkCancellation()
            code = try await engine.transcribe(plan.request(audio: audioURL),
                                               model: model, text: textURL, report: reportURL)
        } catch {
            return end(.failed(message(for: error)), report: report, reportValue: nil, text: nil)
        }

        let finished = now()
        let after = ProcessCounters.read()
        let written = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""
        let transcription = TranscriptionReport.parse(written)
        report.append("phase\t3\ttranscribe_done\t\(fixed(finished))")
        report.append("counters\tfootprint_before\t\(field(before?.footprintBytes))\tfootprint_after\t\(field(after?.footprintBytes))"
            + "\tdisk_read\t\(field(after?.diskBytesRead))\tpageins\t\(field(after?.pageIns))")
        if let transcription {
            report.append("transcription\tlanguage\t\(transcription.language)"
                + "\tsample_rate_hz\t\(transcription.sampleRateHz)\tcontract_hz\t\(transcription.contractSampleRateHz)"
                + "\tchannels\t\(transcription.channels)"
                + "\tsamples\t\(transcription.samples)\tseconds\t\(String(format: "%.3f", transcription.seconds))"
                + "\trms\t\(String(format: "%.4f", transcription.rms))"
                + "\trequested_s\t\(String(format: "%.3f", transcription.requestedSeconds))"
                + "\tcontract_max_s\t\(String(format: "%.3f", transcription.contractMaxSeconds))"
                + "\ttranscribe_s\t\(String(format: "%.3f", transcription.transcribeSeconds))"
                + "\ttokens\t\(transcription.tokens)"
                + "\ttokens_per_s\t\(String(format: "%.2f", transcription.tokensPerSecond))"
                + "\trealtime\t\(String(format: "%.2f", transcription.realtimeFactor))"
                + "\tcomplete\t\(transcription.complete)"
                + "\ttext_bytes\t\(transcription.textBytes)"
                + "\ttranscript_bytes\t\(transcription.transcriptBytes)")
        }
        guard code == 0, let transcription else {
            return end(.failed(failureReason(code: code, report: written)),
                       report: report, reportValue: nil, text: nil)
        }
        // The file the engine says it wrote, as it is on disk. A transcript that
        // is missing or a different size than the report claims is a failure, not
        // a run to be counted.
        let transcript = (try? String(contentsOf: textURL, encoding: .utf8)) ?? ""
        let attributes = try? FileManager.default.attributesOfItem(atPath: textURL.path)
        let bytesOnDisk = (attributes?[.size] as? NSNumber)?.int64Value
        report.append("text\tfile\t\(textURL.lastPathComponent)\tbytes_report\t\(transcription.transcriptBytes)"
            + "\tbytes_on_disk\t\(field(bytesOnDisk))")
        guard bytesOnDisk == Int64(transcription.transcriptBytes) else {
            return end(.failed("the transcript file is \(bytesOnDisk.map(String.init) ?? "missing"); the engine "
                + "reported \(transcription.transcriptBytes) bytes"),
                report: report, reportValue: transcription, text: nil)
        }
        return end(.done, report: report, reportValue: transcription, text: transcript)
    }

    /// Why the engine's call failed, in its own words when the report has them.
    private func failureReason(code: Int32, report: String) -> String {
        if let line = report.split(separator: "\n").first(where: { $0.hasPrefix("APXINF FAILED: ") }) {
            return String(line.dropFirst("APXINF FAILED: ".count))
        }
        let panicked = report.contains("APXINF PANICKED")
        return "the engine returned \(code)" + (panicked ? " and reported a panic" : "")
    }

    private func setStage(_ text: String) {
        lock.lock()
        stageStorage = text
        lock.unlock()
    }

    private func message(for error: Error) -> String {
        (error as? EngineError)?.message ?? error.localizedDescription
    }

    private func field(_ value: Int64?) -> String {
        value.map(String.init) ?? ""
    }
}

public struct TranscriptionResult: Sendable, Hashable {
    public let plan: TranscriptionPlan
    public let reportURL: URL
    /// The transcript file the engine wrote.
    public let textURL: URL
    /// The resampled input the engine read: 16 kHz mono, written by the app.
    public let audioURL: URL
    public let status: TranscriptionStatus
    /// Nil when the engine's lines were not all there, whatever the status.
    public let report: TranscriptionReport?
    /// The transcript as read back from its file. Nil unless the run is done.
    public let text: String?
}
