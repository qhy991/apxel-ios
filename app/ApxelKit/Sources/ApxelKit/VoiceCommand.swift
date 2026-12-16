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

    public enum Result: Equatable, Sendable {
        case discard, send(String), review(String)
    }

    public mutating func finish(_ transcript: String, active: Bool) -> String? {
        if case let .send(text) = resolve(transcript, active: active) { return text }
        return nil
    }

    public mutating func resolve(_ transcript: String, active: Bool) -> Result {
        guard phase == .transcribing else { return .discard }
        phase = .idle
        let value = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard active, !value.isEmpty else { return .discard }
        return Self.looksRepeated(value) ? .review(value) : .send(value)
    }

    // Repeated speech may be intentional. Preserve the original for editing
    // instead of collapsing a potentially different time, amount or negation.
    private static func looksRepeated(_ text: String) -> Bool {
        guard text.utf8.count <= 4096 else { return true }
        let characters = text.lowercased().filter { $0.isLetter || $0.isNumber }
        let count = characters.count
        guard count >= 12 else { return false }
        let chars = Array(characters)
        for width in 6...min(128, count / 2) {
            // Catch both a doubled command and a runaway loop with a partial last turn.
            guard chars[0..<width].elementsEqual(chars[width..<(2 * width)]) else { continue }
            if count == 2 * width || (count >= 3 * width &&
                chars[0..<width].elementsEqual(chars[(2 * width)..<(3 * width)])) {
                return true
            }
        }
        return false
    }
}
