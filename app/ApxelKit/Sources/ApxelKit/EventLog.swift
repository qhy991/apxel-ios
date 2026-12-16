import Darwin
import Foundation

/// A second file of a measurement run, for what the run itself cannot see: when
/// the app was told it would go to the background, when it came back, when its
/// window lost or took the foreground, and a heartbeat while the process runs.
///
/// The report and the samples say what the run did. A run that stops writing
/// both says nothing about why, because nothing in it is running. This file is
/// written by a thread that does nothing else, and the app's own lifecycle
/// notices are written here as they arrive, so a stalled run still has a record
/// next to it.
///
/// Every line is one `write` to the kernel, like the samples file. A line that
/// cannot be written is lost; the process being measured is not stopped for it.
public final class EventLog: @unchecked Sendable {
    public static let header = "t_ms\tkind\twhat"
    private static let heartbeat = "heartbeat"

    private let clock: ProcessClock
    private let file: LineFile
    private let lock = NSLock()
    private var stopping = false
    private var started = false
    private var finished = false
    private var exit: CheckedContinuation<Void, Never>?

    /// Nil when the file cannot be created.
    public init?(url: URL, clock: ProcessClock) {
        guard let file = LineFile(url: url) else { return nil }
        self.file = file
        self.clock = clock
    }

    /// The run's file is `<name>.events.tsv`.
    public static func url(for name: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(name).events.tsv")
    }

    public func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        file.append(Self.header)
        let thread = Thread { [self] in loop() }
        thread.name = "apxel-events"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// One line, now. Tabs and line breaks in `what` would make it more than one line.
    public func note(_ kind: String, _ what: String = "") {
        let clean = what.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        file.append([fixed(clock.nowMilliseconds), kind, clean].joined(separator: "\t"))
    }

    /// Takes one last heartbeat, ends the thread and closes the file.
    public func finish() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
                return
            }
            stopping = true
            let earlier = exit
            exit = continuation
            lock.unlock()
            earlier?.resume()
        }
    }

    private func loop() {
        while true {
            // The sampler thread reads the kernel's counters for the same
            // moment, so one heartbeat a second costs one wake-up of this
            // thread and nothing else.
            sleep(1)
            file.append([fixed(clock.nowMilliseconds), Self.heartbeat, ""].joined(separator: "\t"))
            lock.lock()
            let stop = stopping
            lock.unlock()
            if stop { break }
        }
        file.finish()
        lock.lock()
        finished = true
        let waiting = exit
        exit = nil
        lock.unlock()
        waiting?.resume()
    }

    private func fixed(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}
