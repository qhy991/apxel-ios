import ApxelKit
import SwiftUI

/// One in-memory queue per Assistant. Yield to user work and discard the
/// unsaved observations when leaving the app or changing memory permissions.
@MainActor @Observable
final class TaskReviews {
    private var chat = UUID()
    private var pending: [MemoryReflection] = []
    private(set) var ticket = 0
    private(set) var status = ""
    private(set) var running = false

    func newSession() { chat = UUID() }

    func discard() {
        pending.removeAll()
        newSession()
        ticket &+= 1
        status = ""
    }

    func append(_ observation: MemoryReflection.Observation, to store: MemoryStore, session: UUID? = nil) {
        guard store.reflecting else { return }
        let source: MemorySource
        switch observation {
        case .message: source = .chat
        case .result: source = .task
        }
        let event = MemoryReflection(session: session ?? chat, source: source, observation: observation)
        if pending.count >= 8 { pending.removeFirst() }
        pending.append(event)
        if !running { ticket &+= 1 }
    }

    func process(_ store: MemoryStore, model: ApxelModel?) async {
        guard !running, !pending.isEmpty, store.reflecting else { return }
        guard let model else { status = word("Install Omni for task reviews."); return }
        running = true
        let omni = OmniSession()
        defer {
            omni.releaseModel(on: model.engine)
            running = false
            if Task.isCancelled && !pending.isEmpty { ticket &+= 1 }
        }
        do {
            try await Task.sleep(for: .milliseconds(450))
            while let observation = pending.first {
                try Task.checkCancellation()
                guard UIApplication.shared.applicationState == .active, store.reflecting else { return }
                let info = ProcessInfo.processInfo
                guard !info.isLowPowerModeEnabled, info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
                    status = word("Reviews paused to save power.")
                    return
                }
                let generation = ticket
                do {
                    let result = try await store.reflect(observation) { prompt in
                        try await omni.review(prompt, model: model)
                    }
                    try Task.checkCancellation()
                    status = result == .skip ? word("Reviewed · Nothing new to save") : word("Reviewed on device")
                } catch is CancellationError { return }
                catch { status = word("Review unavailable. Nothing was saved.") }
                guard generation == ticket, !pending.isEmpty else { return }
                pending.removeFirst()
            }
        } catch { return }
    }
}

extension OmniSession {
    @MainActor
    func review(_ prompt: String, model: ApxelModel) async throws -> String {
        try Task.checkCancellation()
        let result = try await ask(on: model.engine, folder: model.store.home(model.entry),
                                   question: prompt, history: [], photo: Data(), sound: Data(), limit: 48) { _ in }
        return result.text
    }
}
