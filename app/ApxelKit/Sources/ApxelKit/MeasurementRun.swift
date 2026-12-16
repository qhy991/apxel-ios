import Darwin
import Foundation

/// What one measurement run does, as the launch arguments ask for it.
public struct MeasurementPlan: Sendable, Hashable {
    public static let defaultTokens = 32
    public static let defaultIntervalMilliseconds = 25

    /// The file names the run writes are built from this, so it is a name, not a path.
    public let name: String
    /// The arm that makes the first call after the model is opened. The other
    /// two follow in their usual order, so across runs every arm is the cold one.
    public let firstArm: DecodeArm
    public let tokens: Int
    public let intervalMilliseconds: Int

    /// Nil when the name is not a name or a count is out of range.
    public init?(name: String, firstArm: DecodeArm,
                 tokens: Int = MeasurementPlan.defaultTokens,
                 intervalMilliseconds: Int = MeasurementPlan.defaultIntervalMilliseconds) {
        guard LaunchName.isValid(name), (2 ... 512).contains(tokens),
              (5 ... 1000).contains(intervalMilliseconds) else { return nil }
        self.name = name
        self.firstArm = firstArm
        self.tokens = tokens
        self.intervalMilliseconds = intervalMilliseconds
    }

    public var armOrder: [DecodeArm] {
        let all = DecodeArm.allCases
        let first = all.firstIndex(of: firstArm) ?? 0
        return (0 ..< all.count).map { all[(first + $0) % all.count] }
    }
}

/// The measurement request in a launch's arguments, or the reason it is not one.
public enum MeasurementArguments: Sendable, Hashable {
    case absent
    case invalid(String)
    case plan(MeasurementPlan)

    /// `--measure --run <name> [--first-arm forward|sync|device] [--tokens n] [--interval-ms n]`.
    /// Without `--measure` nothing is asked for, whatever else was passed.
    public init(_ arguments: [String]) {
        guard arguments.contains("--measure") else { self = .absent; return }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        func count(_ flag: String, _ fallback: Int) -> Int? {
            guard let raw = value(flag) else { return fallback }
            return Int(raw)
        }
        guard let name = value("--run") else {
            self = .invalid("--measure needs --run <name>")
            return
        }
        guard LaunchName.isValid(name) else {
            self = .invalid("--run takes 1 to \(LaunchName.longest) lowercase letters, digits and dashes, and no path")
            return
        }
        let armName = value("--first-arm") ?? DecodeArm.forward.name
        guard let arm = DecodeArm.allCases.first(where: { $0.name == armName }) else {
            self = .invalid("--first-arm takes one of: \(DecodeArm.allCases.map(\.name).joined(separator: ", "))")
            return
        }
        guard let tokens = count("--tokens", MeasurementPlan.defaultTokens),
              let interval = count("--interval-ms", MeasurementPlan.defaultIntervalMilliseconds) else {
            self = .invalid("--tokens and --interval-ms take whole numbers")
            return
        }
        guard let plan = MeasurementPlan(name: name, firstArm: arm, tokens: tokens, intervalMilliseconds: interval) else {
            self = .invalid("--tokens takes 2 to 512, --interval-ms takes 5 to 1000")
            return
        }
        self = .plan(plan)
    }
}

public enum MeasurementStatus: Sendable, Hashable {
    case done
    case notPlaced
    case failed(String)

    /// The line the report ends with. A report without one was cut off.
    public var line: String {
        switch self {
        case .done: return "status\tdone"
        case .notPlaced: return "status\tnot-placed"
        case .failed(let reason): return "status\tfailed\t\(MeasurementRun.flat(reason))"
        }
    }
}

/// One arm call of a run, placed on the process's clock.
public struct MeasuredArm: Sendable, Hashable {
    public let arm: DecodeArm
    public let beginMilliseconds: Double
    public let endMilliseconds: Double
    public let run: BenchRun
}

public struct MeasurementResult: Sendable, Hashable {
    public let plan: MeasurementPlan
    public let reportURL: URL
    public let samplesURL: URL
    public let eventsURL: URL
    public let status: MeasurementStatus
    public let arms: [MeasuredArm]
}

/// One cold start, measured: open the placed model, then call each of the three
/// decode arms once, sampling the process's counters throughout.
///
/// Every time is milliseconds since the process started. The report and the
/// samples are appended to as the run goes, so what a script finds after the
/// process is gone is everything it did up to that moment. The run does not
/// end the process; the script does.
///
/// This type owns no screen state. It drives the engine through the same
/// protocol the screens use, and the engine's own per-step timing is left off:
/// the bridge's `engine_timing` writes a scratch file inside the engine.
public final class MeasurementRun: @unchecked Sendable {
    public static let formatVersion = 1

    public let plan: MeasurementPlan
    private let engine: ApxEngine
    private let store: ModelStore
    private let entry: ModelEntry
    private let directory: URL
    private let lock = NSLock()
    private var stageStorage = "starting"
    private var events: EventLog?

    /// Writes one line to the run's event file. A run that is over has no file
    /// to write to, and the note is dropped.
    public func note(_ kind: String, _ what: String = "") {
        eventLog()?.note(kind, what)
    }

    /// What the run is doing, for a screen to show.
    public var stage: String {
        lock.lock()
        defer { lock.unlock() }
        return stageStorage
    }

    // The lock is not available in an async function, so the two places that
    // read or write `events` from one go through these.

    /// The event log, or nil when the run has none yet or is over.
    private func eventLog() -> EventLog? {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    /// Makes `log` the run's event log and starts it.
    private func adopt(_ log: EventLog) {
        lock.lock()
        events = log
        lock.unlock()
        log.start()
    }

    /// Hands the run's event log over and forgets it, so a note that arrives
    /// after the run is over goes nowhere.
    private func releaseEventLog() -> EventLog? {
        lock.lock()
        defer { lock.unlock() }
        let log = events
        events = nil
        return log
    }

    public init(engine: ApxEngine, store: ModelStore, entry: ModelEntry, plan: MeasurementPlan, directory: URL) {
        self.engine = engine
        self.store = store
        self.entry = entry
        self.plan = plan
        self.directory = directory
    }

    /// Where the app writes a run: Documents/Measurements.
    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Measurements")
    }

    public func run() async -> MeasurementResult {
        let reportURL = directory.appendingPathComponent("\(plan.name).report.txt")
        let samplesURL = directory.appendingPathComponent("\(plan.name).samples.tsv")
        let eventsURL = EventLog.url(for: plan.name, in: directory)
        var arms: [MeasuredArm] = []

        func end(_ status: MeasurementStatus, clock: ProcessClock?, report: LineFile?, sampler: MeasurementSampler?) async -> MeasurementResult {
            if let sampler { await sampler.finish() }
            // Only a run that finished has a last phase. A run that failed stops where it did.
            if status == .done, let clock { report?.append("phase\t5\tdone\t\(fixed(clock.nowMilliseconds))") }
            report?.append(status.line)
            report?.finish()
            if let log = releaseEventLog() { await log.finish() }
            setStage(status == .done ? "done" : "stopped: " + status.line)
            return MeasurementResult(plan: plan, reportURL: reportURL, samplesURL: samplesURL, eventsURL: eventsURL,
                                     status: status, arms: arms)
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return await end(.failed("could not create \(directory.path): \(error.localizedDescription)"), clock: nil, report: nil, sampler: nil)
        }
        guard let clock = ProcessClock.read() else {
            return await end(.failed("the kernel did not report when this process started"), clock: nil, report: nil, sampler: nil)
        }
        guard let report = LineFile(url: reportURL) else {
            return await end(.failed("could not create \(reportURL.path)"), clock: nil, report: nil, sampler: nil)
        }
        guard let sampler = MeasurementSampler(url: samplesURL, clock: clock,
                                               intervalMilliseconds: plan.intervalMilliseconds) else {
            return await end(.failed("could not create \(samplesURL.path)"), clock: clock, report: report, sampler: nil)
        }
        // The event file is not required: a run without it measures the same.
        if let log = EventLog(url: eventsURL, clock: clock) {
            adopt(log)
        }
        func now() -> Double { clock.milliseconds(sinceStart: ProcessClock.ticks()) }

        let wall = Date().timeIntervalSince1970
        report.append("# apxel-measurement \(Self.formatVersion)")
        report.append("# name\t\(plan.name)\tfirst_arm\t\(plan.firstArm.name)\ttokens\t\(plan.tokens)"
            + "\tinterval_ms\t\(plan.intervalMilliseconds)")
        report.append("# pid\t\(getpid())")
        report.append("# clock\tstart_epoch_s_derived\t\(fixed(wall - now() / 1000))\tnow_ms\t\(fixed(now()))")
        for line in (engine.buildInfo() ?? "none").split(separator: "\n") {
            report.append("build\t\(Self.flat(String(line)))")
        }

        setStage("checking the placed model")
        report.append("phase\t0\tstart\t\(fixed(now()))")
        sampler.start()
        note("run", "started")

        guard store.isPlaced(entry) else {
            setStage("no model is placed")
            return await end(.notPlaced, clock: clock, report: report, sampler: sampler)
        }
        guard let chat = entry.chat else {
            return await end(.failed("\(entry.id) is a \(entry.purpose.rawValue) model; this run opens a chat model"),
                             clock: clock, report: report, sampler: sampler)
        }

        // An APFS clone has a fresh file identity without copying the weights.
        // A new process alone can inherit a warm cache. Always check disk_read.
        var weights = store.fileURL(entry, chat.weights)
        let clone = CommandLine.arguments.contains("--fresh-mapping")
        report.append("# fresh_mapping\t\(clone)\tread_ahead_requested\t\(!CommandLine.arguments.contains("--no-read-ahead"))")
        if clone {
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
            guard clonefile(weights.path, copy.path, 0) == 0 else {
                return await end(.failed("clonefile errno \(errno)"), clock: clock, report: report, sampler: sampler)
            }
            weights = copy
        }
        defer { if clone { try? FileManager.default.removeItem(at: weights) } }

        setStage("opening the model")
        note("stage", "open")
        sampler.mark(1)
        let openBegin = now()
        report.append("phase\t1\topen\t\(fixed(openBegin))")
        let info: EngineOpenInfo
        do {
            info = try await engine.open(model: weights,
                                         tokenizer: store.fileURL(entry, chat.tokenizer))
        } catch {
            return await end(.failed(message(for: error)), clock: clock, report: report, sampler: sampler)
        }
        let openEnd = now()
        let counters = ProcessCounters.read()
        report.append("open\tbegin_ms\t\(fixed(openBegin))\tend_ms\t\(fixed(openEnd))"
            + "\ttokenizer_s\t\(fixed(info.tokenizerSeconds))\tload_s\t\(fixed(info.loadSeconds))"
            + "\tfile_bytes\t\(Int64(info.fileBytes))\tmapped_bytes\t\(Int64(info.mappedBytes))"
            + "\tcopied_bytes\t\(Int64(info.copiedBytes))"
            + "\tfootprint\t\(field(counters?.footprintBytes))\texternal\t\(field(counters?.externalBytes))"
            + "\tpageins\t\(field(counters?.pageIns))\tdisk_read\t\(field(counters?.diskBytesRead))"
            + "\tmapping\t\(Self.flat(info.mappingLine ?? "none"))")

        for arm in plan.armOrder {
            setStage("arm \(arm.name)")
            note("stage", "arm \(arm.name)")
            sampler.mark(2 + Int(arm.rawValue))
            let begin = now()
            report.append("phase\t\(2 + Int(arm.rawValue))\t\(arm.name)\t\(fixed(begin))")
            report.append("arm\t\(arm.name)\tbegin_ms\t\(fixed(begin))")
            let run: BenchRun
            do {
                run = try await engine.bench(arm: arm, promptIds: ReferenceCapture.promptIds,
                                             tokens: plan.tokens, engineTiming: false)
            } catch {
                return await end(.failed(message(for: error)), clock: clock, report: report, sampler: sampler)
            }
            let finished = now()
            arms.append(MeasuredArm(arm: arm, beginMilliseconds: begin, endMilliseconds: finished, run: run))
            report.append("arm\t\(arm.name)\tend_ms\t\(fixed(finished))\ttokens\t\(run.tokens)"
                + "\tfirst_token_ms\t\(fixed(run.firstTokenMs))\tkv_ms\t\(fixed(run.kvMs))"
                + "\ttotal_ms\t\(fixed(run.totalMs))")
            report.append("arm\t\(arm.name)\tids\t\(run.ids.map(String.init).joined(separator: ","))")
            report.append("arm\t\(arm.name)\tstamps_ms\t"
                + run.stampsMs.map { fixed($0) }.joined(separator: ","))
        }

        setStage("closing the model")
        engine.close()
        return await end(.done, clock: clock, report: report, sampler: sampler)
    }

    /// One line of free text: tabs and line breaks would make it more than one field.
    static func flat(_ text: String) -> String {
        text.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
    }

    private func setStage(_ text: String) {
        lock.lock()
        stageStorage = text
        lock.unlock()
    }

    private func fixed(_ value: Double) -> String {
        String(format: "%.3f", value)
    }

    private func field(_ value: Int64?) -> String {
        value.map(String.init) ?? ""
    }

    private func message(for error: Error) -> String {
        (error as? EngineError)?.message ?? error.localizedDescription
    }
}
