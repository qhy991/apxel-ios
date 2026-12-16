import Foundation

/// One take from the phone's microphone, and how long it may run.
public struct RecordingPlan: Sendable, Hashable {
    /// The family reads at most 30 s of audio, so a take stops there.
    public static let longestSeconds = 30
    public let name: String
    public let seconds: Int
    public let url: URL

    /// Nil when the name is not a `LaunchName` or `seconds` is outside
    /// `1...longestSeconds`.
    public init?(name: String, seconds: Int, in directory: URL = SpeechRun.defaultDirectory()) {
        guard LaunchName.isValid(name), Self.accepts(seconds) else { return nil }
        self.name = name
        self.seconds = seconds
        self.url = directory.appendingPathComponent("\(name).wav")
    }

    /// Whether a take of this many seconds is one the family can read.
    public static func accepts(_ seconds: Int) -> Bool {
        (1...longestSeconds).contains(seconds)
    }
}
