import Foundation

/// The name a transcription run is filed under.
///
/// A run the app starts is named in the same shape a script passes to `--run`:
/// lowercase letters, digits and dashes, so the report and the transcript read
/// the same way whichever started it, and a script on this Mac can compare the
/// names. The name is in UTC, for the same reason `AudioNaming` is.
public enum TranscriptionNaming {
    /// `transcribe-20261215-091528`, in UTC.
    public static func stamp(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "transcribe-" + formatter.string(from: date)
    }

    /// How many runs one second may hold: the stamp itself, then `-2` to `-99`.
    public static let namesPerSecond = 100

    /// The suffixes a run writes: its report, its transcript, and the resampled
    /// input it read. A name any of these already holds would be overwritten.
    static let suffixes = ["report.txt", "txt", "16k.wav"]

    /// A name none of whose files is in the folder yet, so a second run in the
    /// same second does not write over the first run's report or transcript.
    ///
    /// Nil when the second is full. The report is opened with `O_TRUNC`, so a
    /// name that is taken is a record that would be lost.
    public static func available(in directory: URL, at date: Date = Date()) -> String? {
        let base = stamp(at: date)
        let fileManager = FileManager.default
        for index in 1...namesPerSecond {
            let name = index == 1 ? base : "\(base)-\(index)"
            let taken = suffixes.contains { suffix in
                fileManager.fileExists(atPath: directory.appendingPathComponent("\(name).\(suffix)").path)
            }
            if !taken { return name }
        }
        return nil
    }
}
