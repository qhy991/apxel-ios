import Darwin
import Foundation

/// Reads the kernel's counters for this process on a thread of its own and
/// appends one line per reading to a file, from before the model is opened
/// until it is told to finish.
///
/// Each line is written as it is taken. A process that jetsam kills partway
/// leaves every sample up to that moment on disk, which is the only record of
/// what it was charged for when it died.
public final class MeasurementSampler: @unchecked Sendable {
    public static let header = "t_ms\tphase\tfootprint\texternal\tpageins\tdisk_read\tdisk_written\tthermal\tlowpower"

    private let clock: ProcessClock
    private let intervalTicks: UInt64
    private let second: UInt64
    private let file: LineFile
    private let lock = NSLock()
    private var phase = 0
    private var stopping = false
    private var started = false
    private var finished = false
    private var exit: CheckedContinuation<Void, Never>?
    /// Thermal state and low-power mode are read once a second: they change
    /// slowly, and asking for them is the one part of a sample that is not a
    /// counter the kernel keeps for the process.
    private var conditions = DeviceConditions.read()
    private var conditionsAt: UInt64 = 0

    /// Nil when the file cannot be created.
    public init?(url: URL, clock: ProcessClock, intervalMilliseconds: Int) {
        guard let file = LineFile(url: url) else { return nil }
        self.file = file
        self.clock = clock
        intervalTicks = clock.ticks(for: Double(intervalMilliseconds))
        second = clock.ticks(for: 1000)
    }

    /// The phase the following samples belong to. The run's report writes the
    /// same numbers with their names, so a sample row can be placed in the run.
    public func mark(_ phase: Int) {
        lock.lock()
        self.phase = phase
        lock.unlock()
    }

    public func start() {
        lock.lock()
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        file.append(Self.header)
        let thread = Thread { [self] in loop() }
        thread.name = "apxel-measure"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }

    /// Takes one last sample, ends the thread and closes the file.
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
        var deadline = ProcessClock.ticks()
        while true {
            let now = ProcessClock.ticks()
            file.append(row(at: now))
            lock.lock()
            let stop = stopping
            lock.unlock()
            if stop { break }
            deadline += intervalTicks
            // Behind schedule: wait one interval from now rather than catch up.
            if deadline <= now { deadline = now + intervalTicks }
            mach_wait_until(deadline)
        }
        file.finish()
        lock.lock()
        finished = true
        let waiting = exit
        exit = nil
        lock.unlock()
        waiting?.resume()
    }

    private func row(at ticks: UInt64) -> String {
        let counters = ProcessCounters.read()
        lock.lock()
        let current = phase
        if ticks &- conditionsAt >= second {
            conditionsAt = ticks
            conditions = DeviceConditions.read()
        }
        let now = conditions
        lock.unlock()
        return [fixed(clock.milliseconds(sinceStart: ticks)), String(current),
                field(counters?.footprintBytes), field(counters?.externalBytes), field(counters?.pageIns),
                field(counters?.diskBytesRead), field(counters?.diskBytesWritten),
                now.thermal.rawValue, now.lowPowerMode ? "1" : "0"]
            .joined(separator: "\t")
    }

    private func field(_ value: Int64?) -> String {
        value.map(String.init) ?? ""
    }

    private func fixed(_ value: Double) -> String {
        String(format: "%.3f", value)
    }
}
