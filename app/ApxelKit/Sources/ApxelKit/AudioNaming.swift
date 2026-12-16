import Foundation

/// Which of the app's two producers wrote a file: the Speak tab, or the
/// microphone.
public enum AudioSource: String, CaseIterable, Sendable {
    case speak
    case record
}

/// The name a screen gives an audio file the app writes.
///
/// A script passes `--run <name>`; a run a person starts is named by the app in
/// the same shape, so a report pulled off the phone reads the same way whichever
/// started it. The name holds only lowercase letters, digits and dashes, which
/// is what `--run` takes and what the report and the WAV are named after.
public enum AudioNaming {
    /// `speak-20261215-091528` or `record-20261216-101500`, in UTC: a phone in
    /// any time zone writes names a script here can compare. The second is in
    /// the name because two runs in one minute are possible; the suffix below
    /// covers two in one second.
    public static func stamp(at date: Date, source: AudioSource = .speak) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return source.rawValue + "-" + formatter.string(from: date)
    }

    /// How many runs one second may hold: the stamp itself, then `-2` to `-99`.
    public static let namesPerSecond = 100

    /// A name of this shape read back: the stamp it carries and which run of
    /// that second it is. `speak-20261215-091528` is run 1 and
    /// `speak-20261215-091528-2` run 2.
    ///
    /// The stamp comes back without the source's prefix, so that files of the
    /// two producers sort against one another by time rather than by the
    /// letters of their prefix.
    ///
    /// Nil for a name of another shape. The stamp's own last field is six digits,
    /// so a trailing number is read as a run number only where the whole shape is
    /// there, and a caller that gets nil can fall back to the name itself.
    public static func parse(_ stem: String) -> (stamp: String, run: Int)? {
        // <source>-<8 digits>-<6 digits>, then an optional -<run>.
        guard let source = AudioSource.allCases.first(where: { stem.hasPrefix("\($0.rawValue)-") }) else {
            return nil
        }
        let fields = stem.dropFirst(source.rawValue.count + 1)
            .split(separator: "-", omittingEmptySubsequences: false)
        guard fields.count == 2 || fields.count == 3,
              fields[0].count == 8, fields[1].count == 6,
              fields[0].allSatisfy(\.isNumber), fields[1].allSatisfy(\.isNumber) else { return nil }
        let stamp = "\(fields[0])-\(fields[1])"
        if fields.count == 2 { return (stamp, 1) }
        guard let run = Int(fields[2]), run >= 1 else { return nil }
        return (stamp, run)
    }

    /// A name whose report and WAV are not in the folder yet, so that a second
    /// run in the same second does not write over the first run's report.
    ///
    /// Nil when the second is full. `SpeechRun` writes its report with
    /// `O_TRUNC`, so a name that is taken is a report that would be lost.
    public static func available(in directory: URL, source: AudioSource = .speak,
                                 at date: Date = Date()) -> String? {
        let base = stamp(at: date, source: source)
        let fileManager = FileManager.default
        for index in 1...namesPerSecond {
            let name = index == 1 ? base : "\(base)-\(index)"
            let taken = ["report.txt", "wav"].contains { suffix in
                fileManager.fileExists(atPath: directory.appendingPathComponent("\(name).\(suffix)").path)
            }
            if !taken { return name }
        }
        return nil
    }
}
