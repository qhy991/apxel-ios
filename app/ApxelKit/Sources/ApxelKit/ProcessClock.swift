import ApxelShim
import Darwin
import Foundation

/// The clock a measurement run reports in: milliseconds since this process started.
///
/// The kernel records when a process started in `rusage_info_v4.ri_proc_start_abstime`,
/// in the units of `mach_absolute_time()`. A probe on the Mac read both and they ran
/// together. the phone reads the same
/// field through the same call the counters already use.
public struct ProcessClock: Sendable, Hashable {
    public let startTicks: UInt64
    public let nanosecondsPerTick: Double

    public init(startTicks: UInt64, nanosecondsPerTick: Double) {
        self.startTicks = startTicks
        self.nanosecondsPerTick = nanosecondsPerTick
    }

    public static func ticks() -> UInt64 { mach_absolute_time() }

    /// Nil when the kernel would not answer.
    public static func read() -> ProcessClock? {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        var usage = rusage_info_v4()
        guard apxel_rusage_v4(Int32(getpid()), &usage) == 0 else { return nil }
        return ProcessClock(startTicks: usage.ri_proc_start_abstime,
                            nanosecondsPerTick: Double(info.numer) / Double(info.denom))
    }

    /// Wrapping subtraction: a tick before the recorded start is a wrong number,
    /// not a reason to stop the process that is being measured.
    public func milliseconds(sinceStart ticks: UInt64) -> Double {
        Double(ticks &- startTicks) * nanosecondsPerTick / 1e6
    }

    public var nowMilliseconds: Double { milliseconds(sinceStart: Self.ticks()) }

    /// Ticks that span `milliseconds`.
    public func ticks(for milliseconds: Double) -> UInt64 {
        UInt64(max(0, milliseconds) * 1e6 / nanosecondsPerTick)
    }
}
