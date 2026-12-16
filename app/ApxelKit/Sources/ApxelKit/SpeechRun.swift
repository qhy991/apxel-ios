import Darwin
import Foundation

/// One sentence and the voice that says it, as the launch arguments or a screen's
/// own choices ask for it.
public struct SpeechPlan: Sendable, Hashable {
    public static let defaultVoice = "ryan"
    /// The language a plan asks in when it does not name one: the engine reads
    /// the request and picks the row itself.
    public static let defaultLanguage = SpeechCatalog.autoLanguage
    public static let defaultSeed: UInt64 = 1234
    /// The longest sentence the plan takes, in characters.
    public static let longestText = 512

    /// The file names the run writes are built from this, so it is a name, not a path.
    public let name: String
    public let text: String
    public let voice: String
    public let language: String
    public let seed: UInt64

    /// Nil when the name is not a name, the sentence is empty or too long, or
    /// the voice or the language is not the shape of a config name.
    public init?(name: String, text: String, voice: String = SpeechPlan.defaultVoice,
                 language: String = SpeechPlan.defaultLanguage,
                 seed: UInt64 = SpeechPlan.defaultSeed) {
        guard LaunchName.isValid(name),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.count <= SpeechPlan.longestText,
              !text.contains(where: \.isNewline),
              SpeechCatalog.isConfigName(voice),
              SpeechCatalog.isConfigName(language) else { return nil }
        self.name = name
        self.text = text
        self.voice = voice
        self.language = language
        self.seed = seed
    }

    /// The engine's request. Its contract takes an instruction as well; the plan
    /// asks with the contract's own default, which is what the Mac runner asks
    /// with.
    public var request: SpeechRequest {
        SpeechRequest(text: text, voice: voice, language: language, seed: seed)
    }
}

/// The speech request in a launch's arguments, or the reason it is not one.
public enum SpeechArguments: Sendable, Hashable {
    case absent
    case invalid(String)
    case plan(SpeechPlan)

    /// `--speak --run <name> --text <sentence> [--voice <v>] [--language <l>] [--seed <n>]`.
    /// Without `--speak` nothing is asked for, whatever else was passed.
    public init(_ arguments: [String]) {
        guard arguments.contains("--speak") else { self = .absent; return }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let name = value("--run") else {
            self = .invalid("--speak needs --run <name>")
            return
        }
        guard let text = value("--text") else {
            self = .invalid("--speak needs --text <sentence>")
            return
        }
        let voice = value("--voice") ?? SpeechPlan.defaultVoice
        let language = value("--language") ?? SpeechPlan.defaultLanguage
        let seed: UInt64
        if let raw = value("--seed") {
            guard let value = UInt64(raw) else {
                self = .invalid("--seed takes a whole number")
                return
            }
            seed = value
        } else {
            seed = SpeechPlan.defaultSeed
        }
        guard let plan = SpeechPlan(name: name, text: text, voice: voice, language: language, seed: seed) else {
            self = .invalid("--run takes 1 to \(LaunchName.longest) lowercase letters, digits and dashes, "
                + "and no path; --voice and --language take a name the model's config holds, like `ono_anna` "
                + "or `chinese`, up to \(SpeechCatalog.longestName) characters; --text takes 1 to "
                + "\(SpeechPlan.longestText) characters on one line")
            return
        }
        self = .plan(plan)
    }
}

public enum SpeechStatus: Sendable, Hashable {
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
public struct SpeechReport: Sendable, Hashable {
    public let sampleRateHz: Int
    /// The rate the family's contract promises, next to what it produced.
    public let contractSampleRateHz: Int
    public let samples: Int
    public let seconds: Double
    public let complete: Bool
    public let rms: Double
    public let peak: Double
    /// Samples outside [-1, 1]. The engine reports a clip that has any.
    public let outsideRange: Int
    public let synthesizeSeconds: Double
    /// The bytes the engine wrote to the WAV file.
    public let wavBytes: Int

    public init(sampleRateHz: Int, contractSampleRateHz: Int, samples: Int, seconds: Double,
                complete: Bool, rms: Double, peak: Double, outsideRange: Int,
                synthesizeSeconds: Double, wavBytes: Int) {
        self.sampleRateHz = sampleRateHz
        self.contractSampleRateHz = contractSampleRateHz
        self.samples = samples
        self.seconds = seconds
        self.complete = complete
        self.rms = rms
        self.peak = peak
        self.outsideRange = outsideRange
        self.synthesizeSeconds = synthesizeSeconds
        self.wavBytes = wavBytes
    }

    /// Reads the engine's lines back. Nil when one of them is missing or does
    /// not hold what it should: a report missing a line is not a summary of a
    /// synthesis, and half a summary is a number from nowhere.
    public static func parse(_ text: String) -> SpeechReport? {
        func after(_ prefix: String) -> String? {
            text.split(separator: "\n").first { $0.hasPrefix(prefix) }
                .map { $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces) }
        }
        func words(_ line: String) -> [String] {
            line.split(separator: " ").map(String.init)
        }
        func drop(_ token: String, _ suffix: Character) -> String? {
            guard token.hasSuffix(String(suffix)) else { return nil }
            return String(token.dropLast())
        }

        // sample rate    24000 Hz (contract 24000)
        guard let rateLine = after("sample rate") else { return nil }
        let rate = words(rateLine)
        guard rate.count == 4, rate[2] == "(contract",
              let sampleRateHz = Int(rate[0]),
              let contract = drop(rate[3], ")").flatMap(Int.init) else { return nil }

        // audio          120960 samples, 5.040 s, complete true
        guard let audioLine = after("audio") else { return nil }
        let audio = words(audioLine)
        guard audio.count == 6, audio[1] == "samples,", audio[3] == "s,",
              let samples = Int(audio[0]),
              let seconds = Double(audio[2]),
              let complete = Bool(audio[5]) else { return nil }

        // level          rms 0.0740, peak 0.5078, 0 samples outside [-1, 1]
        guard let levelLine = after("level") else { return nil }
        let level = words(levelLine)
        guard level.count == 9, level[0] == "rms", level[2] == "peak",
              level[5] == "samples", level[6] == "outside",
              let rms = drop(level[1], ",").flatMap(Double.init),
              let peak = drop(level[3], ",").flatMap(Double.init),
              let outsideRange = Int(level[4]) else { return nil }

        // synthesize     2.478 s, 0.49x realtime
        guard let synthesizeLine = after("synthesize") else { return nil }
        let synthesize = words(synthesizeLine)
        guard synthesize.count >= 2, synthesize[1] == "s,",
              let synthesizeSeconds = Double(synthesize[0]) else { return nil }

        // wav            241964 bytes -> /path
        guard let wavLine = after("wav") else { return nil }
        let wav = words(wavLine)
        guard wav.count >= 2, wav[1] == "bytes", let wavBytes = Int(wav[0]) else { return nil }

        return SpeechReport(sampleRateHz: sampleRateHz, contractSampleRateHz: contract,
                            samples: samples, seconds: seconds, complete: complete,
                            rms: rms, peak: peak, outsideRange: outsideRange,
                            synthesizeSeconds: synthesizeSeconds, wavBytes: wavBytes)
    }
}

/// One speech request, run: the placed model speaks one sentence into a WAV
/// file, and the report says what the model folder was, what the request was
/// and what the waveform measures.
///
/// The report and the WAV are written into the app's Documents/Speech, so a
/// script pulls both from the app's container. Nothing here ends the process.
public final class SpeechRun: @unchecked Sendable {
    public static let formatVersion = 1

    public let plan: SpeechPlan
    private let engine: ApxEngine
    private let store: ModelStore
    private let entry: ModelEntry
    private let directory: URL
    private let lock = NSLock()
    private var stageStorage = "starting"

    public init(engine: ApxEngine, store: ModelStore, entry: ModelEntry,
                plan: SpeechPlan, directory: URL) {
        self.engine = engine
        self.store = store
        self.entry = entry
        self.plan = plan
        self.directory = directory
    }

    /// Where the app writes its audio runs, the Speak tab's and the
    /// microphone's alike: Documents/Speech.
    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Speech")
    }

    /// The WAV files in the folder, newest first, so a page can list what is
    /// there to transcribe. The two producers share the folder: a Speak run and
    /// a microphone take both carry a UTC stamp, and a second run in the same
    /// second carries a trailing `-N`, so the stamp is the first key and the run
    /// number the second. A name of neither shape is still listed, because a
    /// page offers every WAV in the folder, including one copied in; it carries
    /// no stamp, so it sorts below every name that does.
    public static func wavFiles(in directory: URL = SpeechRun.defaultDirectory()) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return contents.filter { $0.pathExtension.lowercased() == "wav" }
            .sorted { newestFirst($0) > newestFirst($1) }
    }

    /// What a listing sorts on: whether the name carries a stamp at all, then
    /// the stamp, the run number, and the stem itself. A name of neither shape
    /// has no stamp to read, so it cannot claim to be the newest and takes the
    /// low keyword; its stem then orders it among the others of its kind. The
    /// stem is the last key so the order stays total when a Speak file and a
    /// take carry the same second.
    private static func newestFirst(_ url: URL) -> (stamped: Int, stamp: String, run: Int, stem: String) {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let parsed = AudioNaming.parse(stem) else { return (0, stem, 1, stem) }
        return (1, parsed.stamp, parsed.run, stem)
    }

    /// What the run is doing, for a screen to show.
    public var stage: String {
        lock.lock()
        defer { lock.unlock() }
        return stageStorage
    }

    public func run() async -> SpeechResult {
        let reportURL = directory.appendingPathComponent("\(plan.name).report.txt")
        let wavURL = directory.appendingPathComponent("\(plan.name).wav")

        func end(_ status: SpeechStatus, report: LineFile?, speech: SpeechReport?) -> SpeechResult {
            report?.append(status.line)
            report?.finish()
            setStage(status == .done ? "done" : "stopped: " + status.line)
            return SpeechResult(plan: plan, reportURL: reportURL, wavURL: wavURL,
                                status: status, speech: speech)
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return end(.failed("could not create \(directory.path): \(error.localizedDescription)"), report: nil, speech: nil)
        }
        guard let report = LineFile(url: reportURL) else {
            return end(.failed("could not create \(reportURL.path)"), report: nil, speech: nil)
        }
        guard let clock = ProcessClock.read() else {
            return end(.failed("the kernel did not report when this process started"), report: report, speech: nil)
        }
        func now() -> Double { clock.milliseconds(sinceStart: ProcessClock.ticks()) }
        func fixed(_ value: Double) -> String { String(format: "%.3f", value) }

        report.append("# apxel-speech \(Self.formatVersion)")
        report.append("# name\t\(plan.name)\tvoice\t\(plan.voice)\tseed\t\(plan.seed)")
        report.append("# text\t\(Self.flat(plan.text))")
        report.append("# pid\t\(getpid())")
        report.append("# clock\tstart_epoch_s_derived\t\(fixed(Date().timeIntervalSince1970 - now() / 1000))"
            + "\tnow_ms\t\(fixed(now()))")
        for line in (engine.buildInfo() ?? "none").split(separator: "\n") {
            report.append("build\t\(Self.flat(String(line)))")
        }
        report.append("phase\t0\tstart\t\(fixed(now()))")

        setStage("checking the placed model")
        guard store.isPlaced(entry) else {
            return end(.notPlaced, report: report, speech: nil)
        }
        // The engine reads a model folder, not a chat handle, so this run does
        // not open the model and two runs may follow one another.
        let model = store.home(entry)
        let before = ProcessCounters.read()
        report.append("phase\t1\tspeak\t\(fixed(now()))")
        setStage("speaking")

        let code: Int32
        do {
            code = try await engine.speak(plan.request, model: model, wav: wavURL, report: reportURL)
        } catch {
            return end(.failed(message(for: error)), report: report, speech: nil)
        }

        let finished = now()
        let after = ProcessCounters.read()
        let written = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""
        let speech = SpeechReport.parse(written)
        report.append("phase\t2\tspeak_done\t\(fixed(finished))")
        report.append("counters\tfootprint_before\t\(field(before?.footprintBytes))\tfootprint_after\t\(field(after?.footprintBytes))"
            + "\tdisk_read\t\(field(after?.diskBytesRead))\tpageins\t\(field(after?.pageIns))")
        if let speech {
            report.append("speech\tsample_rate_hz\t\(speech.sampleRateHz)\tcontract_hz\t\(speech.contractSampleRateHz)"
                + "\tsamples\t\(speech.samples)\tseconds\t\(String(format: "%.3f", speech.seconds))"
                + "\tcomplete\t\(speech.complete)\trms\t\(String(format: "%.4f", speech.rms))"
                + "\tpeak\t\(String(format: "%.4f", speech.peak))"
                + "\toutside_range\t\(speech.outsideRange)"
                + "\tsynthesize_s\t\(String(format: "%.3f", speech.synthesizeSeconds))"
                + "\twav_bytes\t\(speech.wavBytes)")
        }
        guard code == 0, let speech else {
            return end(.failed(failureReason(code: code, report: written)), report: report, speech: nil)
        }
        // The file the engine says it wrote, as it is on disk. A WAV that is
        // missing or a different size than the report claims is a failure, not
        // a run to be counted.
        let attributes = try? FileManager.default.attributesOfItem(atPath: wavURL.path)
        let bytesOnDisk = (attributes?[.size] as? NSNumber)?.int64Value
        report.append("wav\tfile\t\(wavURL.lastPathComponent)\tbytes_report\t\(speech.wavBytes)"
            + "\tbytes_on_disk\t\(field(bytesOnDisk))")
        guard bytesOnDisk == Int64(speech.wavBytes) else {
            return end(.failed("the WAV file is \(bytesOnDisk.map(String.init) ?? "missing"); the engine reported "
                + "\(speech.wavBytes) bytes"), report: report, speech: speech)
        }
        return end(.done, report: report, speech: speech)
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

    /// One line of free text: tabs and line breaks would make it more than one field.
    static func flat(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }
}

public struct SpeechResult: Sendable, Hashable {
    public let plan: SpeechPlan
    public let reportURL: URL
    public let wavURL: URL
    public let status: SpeechStatus
    /// Nil when the engine's lines were not all there, whatever the status.
    public let speech: SpeechReport?
}
