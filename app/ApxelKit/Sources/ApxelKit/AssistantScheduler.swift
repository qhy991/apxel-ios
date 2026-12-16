import Foundation
import Observation

public enum AssistantWork: Sendable, Equatable {
    case planning, conversation, mail, transcription
}

/// All selection is over already verified, locally installed entries. No task starts a download.
public enum AssistantRouting {
    public static func select(_ work: AssistantWork, installed: [ModelEntry], preferred: String?,
                              warm: String?, constrained: Bool) -> ModelEntry? {
        func first(_ entries: [ModelEntry]) -> ModelEntry? {
            for candidate in entries where installed.contains(candidate) { return candidate }
            return nil
        }
        if work == .transcription {
            return first([ModelManifest.whisperLargeV3Turbo, ModelManifest.lfm3Omni])
        }
        let small: [ModelEntry] = [ModelManifest.miniCPM5_2B, ModelManifest.qwen3_06B]
        if work == .planning {
            // LFM's current chat template can spend the entire routing budget on reasoning.
            // Don't start a large model just to classify a request on a hot phone.
            let allowed = constrained ? [ModelManifest.qwen3_06B] : small + [ModelManifest.miniCPM5_15B]
            if let entry = allowed.first(where: { $0.id == warm && installed.contains($0) }) { return entry }
            return first(allowed)
        }
        let chats = installed.filter { $0.chat != nil }
        if constrained {
            return chats.filter { $0 != ModelManifest.miniCPM5_15B }.min { $0.totalBytes < $1.totalBytes }
        }
        return chats.first { $0.id == preferred } ?? chats.first { $0.id == warm } ?? chats.first
    }
}

/// Owns a single assistant engine. A model switch frees its predecessor on that engine's owner thread.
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
    private var discardAfterRun = false
    private var epoch = 0

    public init(engine: ApxEngine) { self.engine = engine }

    public func configure(installed: [ModelEntry], preferred: String?, store: ModelStore) {
        if self.preferred != preferred || current.map({ !installed.contains($0.entry) }) == true {
            release()
        }
        self.installed = installed
        self.preferred = preferred
        self.store = store
    }

    private var constrained: Bool {
        ProcessInfo.processInfo.isLowPowerModeEnabled ||
            ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    }

    public func selected(for job: AssistantWork) -> ModelEntry? {
        AssistantRouting.select(job, installed: installed, preferred: preferred,
                                warm: current?.isOpen == true ? current?.entry.id : nil, constrained: constrained)
    }

    public func release() {
        guard work == nil else { discardAfterRun = true; return }
        current?.closeModel()
        current = nil
    }

    public func cancel() {
        epoch &+= 1
        current?.stop()
        release()
    }

    public func generate(_ prompt: String, for job: AssistantWork) async throws -> String {
        try Task.checkCancellation()
        guard job != .transcription, work == nil, let store, let entry = selected(for: job) else {
            throw EngineError.unavailable
        }
        if current?.entry != entry {
            release()
            let next = ApxelModel(engine: engine, store: store, entry: entry)
            next.refresh()
            current = next
        }
        guard let current, current.isPlaced else { throw EngineError.notOpen }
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
            } else if job == .planning {
                current.newConversation()
            }
        }
        current.thinking = false
        current.maxTokens = switch job {
        case .planning: 80
        case .mail: 384
        default: 512
        }
        await current.openModel()
        guard epoch == ticket, !Task.isCancelled else { throw CancellationError() }
        guard current.isOpen else { throw EngineError.refused(current.failure?.message ?? entry.displayName) }
        if job != .conversation { current.newConversation() }
        await current.send(prompt)
        guard epoch == ticket, !Task.isCancelled else { throw CancellationError() }
        if let failure = current.failure { throw EngineError.refused(failure.message) }
        guard let last = current.messages.last, last.role == .assistant, !last.text.isEmpty else {
            throw EngineError.unavailable
        }
        return last.text
    }
}
