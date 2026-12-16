import Foundation
import Observation

public struct ChatMessage: Identifiable, Sendable, Hashable {
    public enum Role: Sendable, Hashable {
        case user, assistant
    }

    public let id: UUID
    public let role: Role
    public var text: String

    public init(id: UUID = UUID(), role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}

/// One arm call on the capability panel, with everything read around it.
public struct CapabilitySample: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let round: Int
    public let run: BenchRun
    public let steady: SteadyRate?
    /// Bytes the kernel counted as read from disk during this call. Nil when a
    /// counter could not be read.
    public let flash: FlashRead?
    public let conditions: DeviceConditions
    /// The first engine call after the model was opened in this launch.
    public let firstCallAfterOpen: Bool

    public init(id: UUID = UUID(), round: Int, run: BenchRun, steady: SteadyRate?,
                flash: FlashRead?, conditions: DeviceConditions, firstCallAfterOpen: Bool) {
        self.id = id
        self.round = round
        self.run = run
        self.steady = steady
        self.flash = flash
        self.conditions = conditions
        self.firstCallAfterOpen = firstCallAfterOpen
    }
}

/// What the screens show and what they do. It owns no engine: it is handed one,
/// so the same model runs in the app, in the tests, and in the Mac driver.
///
/// Nothing happens in `init`: creating the model starts no thread and reads no
/// file, because the app is not allowed to work on its launch path.
@MainActor
@Observable
public final class ApxelModel {
    public let engine: ApxEngine
    public let store: ModelStore
    public let entry: ModelEntry

    // Deployment
    public private(set) var deployment: DeploymentState = .nothingImported
    public private(set) var progress: ImportProgress?
    public private(set) var failure: Failure?

    // Engine
    public private(set) var isOpen = false
    public private(set) var isOpening = false
    public private(set) var openInfo: EngineOpenInfo?
    public private(set) var ledger: PlacementLedger?
    /// The latest reading of the kernel's counters for this process.
    public private(set) var counters: ProcessCounters?
    /// True while any engine call or import is running. One at a time.
    public private(set) var busy = false
    /// True from the moment a chat turn is handed to the engine until the
    /// engine returns. A stop asked for outside that window would land on the
    /// next turn, so `stop()` ignores it.
    public private(set) var turnRunning = false

    // Chat
    public private(set) var messages: [ChatMessage] = []
    public private(set) var streamingText: String?
    public private(set) var turnStats: TurnStats?
    /// Tokens published so far in the running turn, and seconds since the first.
    public private(set) var liveTokens = 0
    public private(set) var liveSeconds: Double = 0
    public private(set) var turnCount = 0
    /// The engine opens with reasoning on, so this starts on too: the switch
    /// always shows what the engine is doing.
    public var thinking = true {
        didSet { engine.setThinking(thinking) }
    }
    public var maxTokens = 512

    // Capability
    public var selectedArm: DecodeArm = .device
    public private(set) var samples: [CapabilitySample] = []
    public private(set) var measuringArm: DecodeArm?
    public private(set) var callsCompleted = 0
    public private(set) var callsPlanned = 0
    public private(set) var stopAfterArm = false
    private var firstCallAfterOpen = true

    public func stopMeasurement() {
        if measuringArm != nil { stopAfterArm = true }
    }

    // Each callback contains the full answer. Keep only the newest pending
    // snapshot, but timestamp and count tokens before any UI frames are skipped.
    private struct Snapshot: Sendable {
        let text: String
        let tokensAfterFirst: Int
        let seconds: Double
    }

    private final class StreamClock: @unchecked Sendable {
        private let lock = NSLock()
        private var first: TimeInterval?

        func snapshot(_ piece: StreamPiece) -> Snapshot {
            let now = ProcessInfo.processInfo.systemUptime
            return lock.withLock {
                let start = first ?? now
                first = start
                return Snapshot(text: piece.text, tokensAfterFirst: max(0, piece.index - (piece.done ? 2 : 1)),
                                seconds: now - start)
            }
        }
    }

    private var pieces: AsyncStream<Snapshot>.Continuation?
    private var pieceTask: Task<Void, Never>?
    private var receive: @Sendable (StreamPiece) -> Void = { _ in }

    public init(engine: ApxEngine, store: ModelStore, entry: ModelEntry = ModelManifest.miniCPM5_15B) {
        self.engine = engine
        self.store = store
        self.entry = entry
    }

    public var hasEngine: Bool { engine.buildInfo() != nil }

    public var isPlaced: Bool { deployment.isPlaced }

    /// The receipt next to a placed model, as the deploy screen shows it.
    public var receipt: PlacementReceipt? {
        isPlaced ? store.receipt(entry) : nil
    }

    /// Why a deployment was refused, in the digest check's own words.
    public var refusalReasons: [String] {
        if case .refused(let checks) = deployment { return Deployment.reasons(checks: checks) }
        return []
    }

    /// Records a failure in the system's own words, such as the file picker
    /// refusing before anything was read.
    public func reportFailure(_ text: String) {
        failure = .system(text)
    }

    // MARK: - Deployment

    /// Looks at what is on disk. Called after the first frame, never during launch.
    public func refresh() {
        partialBytes = store.partialBytes(entry)
        deployment = store.isPlaced(entry) ? .placed : .nothingImported
        counters = ProcessCounters.read()
    }

    public private(set) var partialBytes: Int64 = 0
    private var downloadTask: Task<Void, Never>?
    public private(set) var downloadProvider: DownloadProvider?
    public var downloading: Bool { downloadTask != nil }

    public func download(cellular: Bool, provider: DownloadProvider = .modelScope) {
        guard !busy, !downloading, !isPlaced, entry.repository(provider: provider) != nil else { return }
        downloadProvider = provider
        downloadTask = Task {
            await importModel(from: .hosted(cellular: cellular, provider: provider))
            downloadTask = nil
            downloadProvider = nil
        }
    }

    public func pauseDownload() {
        downloadTask?.cancel()
    }

    public func discardDownload() {
        guard !busy, !downloading else { return }
        store.removeStaging(entry)
        partialBytes = store.partialBytes(entry)
        failure = nil
    }

    public func removeLocalModel() {
        guard !busy, !downloading, isPlaced else { return }
        closeModel()
        do {
            try FileManager.default.removeItem(at: store.home(entry))
            failure = nil
        } catch {
            failure = Failure(error)
        }
        refresh()
    }

    public func closeModel() {
        guard isOpen, !busy else { return }
        engine.close()
        forgetEngine()
    }

    /// Classifies picked files by their names and imports them. Every manifest
    /// name must be among them; one that is not stops the import before that
    /// file is read.
    public func importPickedFiles(_ urls: [URL]) async {
        await importModel(from: .files(urls))
    }

    public func importPickedFolder(_ folder: URL) async {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        await importModel(from: .folder(folder))
    }

    public func importFromURL(_ text: String) async {
        guard let base = Self.downloadURL(text) else {
            failure = .address
            return
        }
        await importModel(from: .download(base: base))
    }

    /// Imports the manifest's files from a folder in the app's Documents, by
    /// the same path picked files take, and removes the folder once that import
    /// placed the model: its files are then a second copy of the placed ones.
    /// A folder that was not placed is kept, with the reason on the deploy
    /// screen. Returns what this import ended with, or nil when it did not run
    /// or failed.
    public func importFolder(named name: String) async -> DeploymentState? {
        let state = await importModel(from: .folder(store.incoming(name)))
        if state?.isPlaced == true { store.removeIncoming(name) }
        return state
    }

    /// The address of a folder that serves both files by their manifest names.
    public static func downloadURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// The state this import ended with, or nil when it did not run or failed.
    @discardableResult
    private func importModel(from source: ImportSource) async -> DeploymentState? {
        guard !busy else { return nil }
        let before = deployment
        if isOpen {
            engine.close()
            forgetEngine()
        }
        busy = true
        let importID = UUID()
        progressID = importID
        deployment = .importing
        progress = nil
        failure = nil
        defer {
            partialBytes = store.partialBytes(entry)
            progressID = nil
            busy = false
            progress = nil
        }
        do {
            let outcome = try await Deployment.importModel(entry, from: source, store: store) { [weak self] event in
                Task { @MainActor [weak self] in
                    guard let self, self.progressID == importID else { return }
                    self.apply(event)
                }
            }
            deployment = outcome.state
            return outcome.state
        } catch {
            deployment = before
            if !Task.isCancelled { failure = Failure(error) }
            return nil
        }
    }

    private var progressID: UUID?

    private func apply(_ event: ImportEvent) {
        switch event {
        case .progress(let value):
            progress = value
        case .checked(let check):
            if case .verifying(var checks) = deployment {
                checks.append(check)
                deployment = .verifying(checks)
            } else {
                deployment = .verifying([check])
            }
        }
    }

    // MARK: - Engine

    public func openModel() async {
        guard isPlaced, !busy, !isOpen else { return }
        guard entry.purpose == .chat else {
            failure = .notAChatModel(entry.displayName)
            return
        }
        busy = true
        isOpening = true
        failure = nil
        defer {
            busy = false
            isOpening = false
        }
        guard let chat = entry.chat else {
            failure = .notAChatModel(entry.displayName)
            return
        }
        do {
            let path = chat.weights.path.hasSuffix(".safetensors")
                ? store.home(entry) : store.fileURL(entry, chat.weights)
            let info = try await engine.open(model: path,
                                             tokenizer: store.fileURL(entry, chat.tokenizer))
            // A new handle starts from the engine's default, so say what the switch shows.
            engine.setThinking(thinking)
            let now = ProcessCounters.read()
            counters = now
            openInfo = info
            ledger = PlacementLedger.fromOpen(
                fileBytes: info.fileBytes, mappedBytes: info.mappedBytes, copiedBytes: info.copiedBytes,
                footprintBytes: now?.footprintBytes ?? -1, externalBytes: now?.externalBytes ?? -1,
                pageIns: now?.pageIns, mappingLine: info.mappingLine)
            isOpen = true
            firstCallAfterOpen = true
        } catch {
            failure = Failure(error)
        }
    }

    private func forgetEngine() {
        isOpen = false
        openInfo = nil
        ledger = nil
        messages = []
        streamingText = nil
        turnStats = nil
        turnCount = 0
        samples = []
        firstCallAfterOpen = true
    }

    // MARK: - Chat

    public func send(_ text: String, tools: String? = nil) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, !busy, !trimmed.isEmpty else { return }
        let previousStats = turnStats
        messages.append(ChatMessage(role: .user, text: trimmed))
        beginStreaming()
        do {
            turnRunning = true
            let stats: TurnStats
            if let tools {
                stats = try await engine.plan(trimmed, tools: tools, maxTokens: maxTokens, onPiece: receive)
            } else {
                stats = try await engine.send(trimmed, maxTokens: maxTokens, onPiece: receive)
            }
            turnRunning = false
            await endStreaming(stats)
        } catch {
            turnRunning = false
            messages.removeLast()
            turnStats = previousStats
            failStreaming(Failure(error))
        }
    }

    /// Draws the last turn again, in `newText` when it is not empty, and
    /// replaces the reply it produced. Decoding is greedy, so the same words
    /// draw the same picture.
    public func reroll(_ newText: String? = nil) async {
        guard isOpen, !busy, messages.count >= 2, messages.last?.role == .assistant else { return }
        let words = newText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = words?.isEmpty == false ? words : nil
        let previous = messages
        let previousStats = turnStats
        messages.removeLast()
        if let replacement { messages[messages.count - 1].text = replacement }
        beginStreaming()
        do {
            turnRunning = true
            let stats = try await engine.reroll(replacement, maxTokens: maxTokens, onPiece: receive)
            turnRunning = false
            await endStreaming(stats)
        } catch {
            turnRunning = false
            messages = previous
            turnStats = previousStats
            failStreaming(Failure(error))
        }
    }

    public func stop() {
        guard turnRunning else { return }
        engine.stop()
    }

    public func newConversation() {
        guard isOpen, !busy else { return }
        engine.reset()
        messages = []
        turnStats = nil
        streamingText = nil
        turnCount = 0
    }

    /// The running turn's rate so far: the tokens after the first over the time
    /// since the first one arrived. Nil until one token has come after the first.
    public var liveRate: Double? {
        guard liveTokens > 0, liveSeconds > 0 else { return nil }
        return Double(liveTokens) / liveSeconds
    }

    /// The finished turn's rate on the same terms, from what the engine measured.
    public var lastRate: Double? {
        guard let turnStats, turnStats.tokens > 1, turnStats.firstTokenSeconds >= 0,
              turnStats.seconds > turnStats.firstTokenSeconds else { return nil }
        return Double(turnStats.tokens - 1) / (turnStats.seconds - turnStats.firstTokenSeconds)
    }

    private func beginStreaming() {
        busy = true
        firstCallAfterOpen = false
        failure = nil
        streamingText = ""
        turnStats = nil
        liveTokens = 0
        liveSeconds = 0
        let clock = StreamClock()
        let (stream, continuation) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
        pieces = continuation
        receive = { continuation.yield(clock.snapshot($0)) }
        pieceTask = Task { @MainActor [weak self] in
            for await snapshot in stream {
                guard let self, !Task.isCancelled else { break }
                self.streamingText = snapshot.text
                self.liveTokens = snapshot.tokensAfterFirst
                self.liveSeconds = snapshot.seconds
            }
        }
    }

    private func endStreaming(_ stats: TurnStats) async {
        turnStats = stats
        pieces?.finish()
        await pieceTask?.value
        pieces = nil
        pieceTask = nil
        // An early stop can finish with no text. The engine still counts the
        // turn, and keeping the pair makes editing that question possible.
        messages.append(ChatMessage(role: .assistant, text: streamingText ?? ""))
        streamingText = nil
        turnCount = (try? await engine.turnCount()) ?? turnCount
        busy = false
    }

    private func failStreaming(_ failure: Failure) {
        self.failure = failure
        pieces?.finish()
        pieceTask?.cancel()
        pieces = nil
        pieceTask = nil
        streamingText = nil
        busy = false
    }

    // MARK: - Capability

    public func runSelectedArm() async {
        await measure(rounds: 1, arms: [selectedArm])
    }

    /// Every arm once per round, in one process, the starting arm moving on
    /// each round so that no arm always pays for going first.
    public func runInterleaved(rounds: Int) async {
        await measure(rounds: max(1, rounds), arms: DecodeArm.allCases)
    }

    public func clearSamples() {
        guard !busy else { return }
        samples = []
    }

    private func measure(rounds: Int, arms: [DecodeArm]) async {
        guard isOpen, !busy else { return }
        busy = true
        failure = nil
        callsCompleted = 0
        callsPlanned = rounds * arms.count
        stopAfterArm = false
        defer {
            counters = ProcessCounters.read()
            measuringArm = nil
            busy = false
        }
        let firstRound = (samples.last?.round ?? -1) + 1
        for round in 0 ..< rounds {
            for offset in 0 ..< arms.count {
                let arm = arms[(offset + round) % arms.count]
                measuringArm = arm
                let before = ProcessCounters.read()
                let conditions = DeviceConditions.read()
                let started = Date()
                let wasFirst = firstCallAfterOpen
                firstCallAfterOpen = false
                do {
                    let run = try await engine.bench(arm: arm, promptIds: ReferenceCapture.promptIds,
                                                    tokens: ReferenceCapture.tokens, engineTiming: false)
                    let wall = Date().timeIntervalSince(started)
                    samples.append(CapabilitySample(
                        round: firstRound + round, run: run, steady: SteadyRate(stampsMs: run.stampsMs),
                        flash: FlashRead(before: before, after: ProcessCounters.read(), seconds: wall),
                        conditions: conditions, firstCallAfterOpen: wasFirst))
                } catch {
                    failure = Failure(error)
                    return
                }
                callsCompleted += 1
                if stopAfterArm { return }
            }
        }
    }

    /// The token-id check for the most recent round in which every arm ran.
    public var armIdentity: ArmIdentity? {
        let rounds = Dictionary(grouping: samples, by: \.round)
        let candidates = rounds.keys.sorted(by: >)
        for round in candidates {
            let runs = rounds[round]?.filter { $0.run.tokens == ReferenceCapture.tokens } ?? []
            let arms = Set(runs.map(\.run.arm))
            guard arms.count == DecodeArm.allCases.count else { continue }
            return ArmIdentity.compare(runs.map { ArmIds(arm: $0.run.arm, ids: $0.run.ids) },
                                      reference: ReferenceCapture.greedyIds)
        }
        return nil
    }

    public func samples(arm: DecodeArm) -> [CapabilitySample] {
        samples.filter { $0.run.arm == arm }
    }

    /// Steady rate over the rounds, each round a rate of its own steps.
    public func steadyRate(arm: DecodeArm) -> Distribution? {
        Distribution(samples(arm: arm).compactMap(\.steady?.tokensPerSecond))
    }

    /// Time to first token over the calls that were not the first after open.
    public func warmTtft(arm: DecodeArm) -> Distribution? {
        Distribution(samples(arm: arm).filter { !$0.firstCallAfterOpen }.map(\.run.firstTokenMs))
    }

    /// Time to first token of the first call after open, when that arm made it.
    public func coldTtft(arm: DecodeArm) -> Distribution? {
        Distribution(samples(arm: arm).filter(\.firstCallAfterOpen).map(\.run.firstTokenMs))
    }

    public func flashRate(arm: DecodeArm) -> Distribution? {
        Distribution(samples(arm: arm).compactMap(\.flash?.bytesPerSecond))
    }
}
