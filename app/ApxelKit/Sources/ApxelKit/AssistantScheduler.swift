import Foundation
import Observation
import os

public enum AssistantWork: Sendable, Equatable {
    case attention, planning, conversation, mail, mailTasks, transcription
}

/// All selection is over already verified, locally installed entries. No task starts a download.
public enum AssistantRouting {
    public static let planners = [ModelManifest.botPsy, ModelManifest.miniCPM5_2B, ModelManifest.qwen3_06B, ModelManifest.miniCPM5_15B]

    /// Keep only an already open, history-free planner. Reserve room for a cold
    /// Whisper load and its working buffers even if its short-lived cache expires.
    static func canRetainPlanner(open: ModelEntry?, selected: ModelEntry?, speech: ModelEntry,
                                 hasHistory: Bool, constrained: Bool, availableBytes: Int) -> Bool {
        open == ModelManifest.botPsy && open == selected && speech == ModelManifest.whisperLargeV3Turbo &&
            !hasHistory && !constrained && availableBytes >= (2560 << 20)
    }

    public static func select(_ work: AssistantWork, installed: [ModelEntry], preferred: String?,
                              warm: String?, constrained: Bool, planner: String? = nil) -> ModelEntry? {
        func first(_ entries: [ModelEntry]) -> ModelEntry? {
            for candidate in entries where installed.contains(candidate) { return candidate }
            return nil
        }
        if work == .attention {
            return constrained ? nil : first([ModelManifest.botPsy])
        }
        if work == .transcription {
            return first([ModelManifest.whisperLargeV3Turbo, ModelManifest.lfm3Omni])
        }
        if work == .planning {
            if constrained { return first([ModelManifest.qwen3_06B]) }
            let available = planners.filter { installed.contains($0) }
            if let selected = available.first(where: { $0.id == planner }) { return selected }
            if available.contains(ModelManifest.botPsy) { return ModelManifest.botPsy }
            return available.first { $0.id == warm } ?? available.first
        }
        if work == .mailTasks && !constrained, installed.contains(ModelManifest.miniCPM5_2B) {
            return ModelManifest.miniCPM5_2B
        }
        let chats = installed.filter { $0.chat != nil }
        if constrained {
            return chats.filter { $0 != ModelManifest.miniCPM5_15B }.min { $0.totalBytes < $1.totalBytes }
        }
        return chats.first { $0.id == preferred } ?? chats.first { $0.id == warm } ?? chats.first
    }
}

/// Owns one chat handle. Whisper can run sequentially on its thread in a separate auxiliary slot.
/// Planner prompts, mail text, and the interactive chat must never share conversation history.
@Observable @MainActor
public final class AssistantScheduler {
    public let engine: ApxEngine
    public private(set) var current: ApxelModel?
    public private(set) var work: AssistantWork?
    public private(set) var lastModel: String?
    public private(set) var lastSeconds: Double?
    public private(set) var installed: [ModelEntry] = []
    private var store: ModelStore?
    private var preferred: String?
    private var planner: String?
    private var discardAfterRun = false
    private var epoch = 0
    private let signposter = OSSignposter(subsystem: "org.apxel.inference", category: "Assistant")

    public init(engine: ApxEngine) { self.engine = engine }

    public func configure(installed: [ModelEntry], preferred: String?, store: ModelStore, planner: String? = nil) {
        if self.preferred != preferred || current.map({ !installed.contains($0.entry) }) == true {
            release()
        }
        self.installed = installed
        self.planner = planner
        self.preferred = preferred
        self.store = store
    }

    private var constrained: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled ||
            ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    public func selected(for job: AssistantWork) -> ModelEntry? {
        AssistantRouting.select(job, installed: installed, preferred: preferred,
                                warm: current?.isOpen == true ? current?.entry.id : nil, constrained: constrained, planner: planner)
    }

    public func release() {
        guard work == nil else { discardAfterRun = true; return }
        current?.closeModel()
        current = nil
    }

    public func releaseConstrainedPlanner() {
        if constrained, current?.entry == ModelManifest.botPsy, current?.messages.isEmpty == true { release() }
    }

    public func prepareForVoice(speech: ModelEntry, useAgent: Bool, availableBytes: Int) {
        guard work == nil, let current else { return }
        let keep = AssistantRouting.canRetainPlanner(
            open: current.isOpen ? current.entry : nil, selected: useAgent ? selected(for: .planning) : nil,
            speech: speech, hasHistory: !current.messages.isEmpty, constrained: constrained,
            availableBytes: availableBytes)
        if !keep || current.failure != nil { release() }
    }

    public func finishVoice(availableBytes: Int) {
        if constrained || availableBytes < (768 << 20) { release() }
    }

    public func cancel() {
        epoch &+= 1
        current?.stop()
        release()
    }

    public func generate(_ request: PlannerRequest, for job: AssistantWork, spoken: Bool = false) async throws -> String {
        if case .attention = request {
            guard job == .attention else { throw EngineError.unavailable }
        } else if job != .planning { throw EngineError.unavailable }
        return try await run(request.prompt, for: job, request: request, spoken: spoken)
    }

    public func generate(_ prompt: String, for job: AssistantWork) async throws -> String {
        guard job != .mailTasks, job != .attention else { throw EngineError.unavailable }
        return try await run(prompt, for: job, request: nil)
    }

    /// Keep just the weights warm across groups. The engine resets the
    /// conversation between calls and releases the model when the batch ends.
    public func selectMailTasks(_ items: MailTaskList) async throws -> (Set<Int>, Bool) {
        guard work == nil, selected(for: .mailTasks) != nil else { return ([], true) }
        defer { release() }
        var selectedIDs = Set<Int>()
        var incomplete = false
        for group in items.groups {
            try Task.checkCancellation()
            let response: String
            do {
                response = try await run(MailTaskList.prompt(group), for: .mailTasks, request: nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                return (selectedIDs, true)
            }
            guard let ids = MailTaskList.selection(response, from: group) else {
                incomplete = true
                continue
            }
            selectedIDs.formUnion(ids)
        }
        return (selectedIDs, incomplete)
    }

    private func run(_ prompt: @autoclosure () -> String, for job: AssistantWork,
                     request: PlannerRequest?, spoken: Bool = false) async throws -> String {
        try Task.checkCancellation()
        guard job != .transcription, work == nil, let store, let entry = selected(for: job) else {
            throw EngineError.unavailable
        }
        let native = entry == ModelManifest.botPsy ? request : nil
        let tools = try native?.schema(spoken: spoken)
        if current?.entry != entry {
            release()
            let next = ApxelModel(engine: engine, store: store, entry: entry)
            next.refresh()
            current = next
        }
        guard let current, current.isPlaced else { throw EngineError.notOpen }
        let interval = signposter.beginInterval("Assistant inference", id: signposter.makeSignpostID(),
                                                "\(String(describing: job), privacy: .public) \(entry.id, privacy: .public)")
        defer { signposter.endInterval("Assistant inference", interval) }
        let started = ProcessInfo.processInfo.systemUptime
        let ticket = epoch
        work = job
        lastModel = entry.displayName
        lastSeconds = nil
        discardAfterRun = false
        defer {
            work = nil
            lastSeconds = ProcessInfo.processInfo.systemUptime - started
            if discardAfterRun || constrained || job == .mail || Task.isCancelled || current.failure != nil {
                release()
            } else if job == .planning || job == .mailTasks || job == .attention {
                current.newConversation()
            }
        }
        let budget = request?.budget(native: native != nil)
        current.thinking = budget?.thinking ?? false
        current.maxTokens = switch job {
        case .planning, .attention: budget?.tokens ?? 128
        case .mailTasks: [ModelManifest.lfm3, ModelManifest.lfm3Q4].contains(entry) ? 768 : 256
        case .mail: constrained ? 384 : 1024
        default: constrained ? 512 : 2048
        }
        await current.openModel()
        guard epoch == ticket, !Task.isCancelled else { throw CancellationError() }
        guard current.isOpen else { throw EngineError.refused(current.failure?.message ?? entry.displayName) }
        if job != .conversation { current.newConversation() }
        await current.send(native?.input ?? prompt(), tools: tools)
        guard epoch == ticket, !Task.isCancelled else { throw CancellationError() }
        if let failure = current.failure { throw EngineError.refused(failure.message) }
        guard let last = current.messages.last, last.role == .assistant, !last.text.isEmpty else {
            throw EngineError.unavailable
        }
        if let request {
            let proposal = native != nil ? request.decode(last.text) : request.validatedJSON(last.text)
            guard let call = proposal else { throw EngineError.unavailable }
            return call
        }
        return last.text
    }
}
