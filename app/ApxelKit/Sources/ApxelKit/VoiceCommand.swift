import Foundation

/// A held recording can only become a command through an intentional release.
/// The recorder may also stop on its own (timeout, interruption or no permission).
public struct VoiceCommand: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, holding, cancelling, transcribing
    }
    public private(set) var phase: Phase = .idle
    public init() {}

    public mutating func begin() {
        if phase == .idle { phase = .holding }
    }

    public mutating func move(up: Double) {
        guard phase == .holding || phase == .cancelling else { return }
        if up >= 56 { phase = .cancelling }
        else if up < 40 { phase = .holding }
    }

    public mutating func release(recording: Bool, active: Bool) -> Bool {
        guard phase == .holding || phase == .cancelling else { return false }
        phase = recording && active && phase == .holding ? .transcribing : .idle
        return phase == .transcribing
    }

    public mutating func cancel() { phase = .idle }

    public mutating func finish(_ transcript: String, active: Bool) -> String? {
        guard phase == .transcribing else { return nil }
        phase = .idle
        let value = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !value.isEmpty else { return nil }
        return value
    }
}
