import ApxelShim
import Darwin
import Foundation

/// The kernel's counters for this process, read once.
///
/// Each field names the call it came from, because a number without its source
/// is not evidence:
/// - `footprintBytes`: `task_vm_info.phys_footprint`, what the system charges
///   the process for. This is the number jetsam accounts against.
/// - `externalBytes`: `task_vm_info.external`, resident pages that are not the
///   process's anonymous memory, so file-backed.
/// - `pageIns`: `task_events_info.pageins`, "number of actual pageins". A count;
///   its unit was not verified, so it is never
///   turned into bytes.
/// - `diskBytesRead`, `diskBytesWritten`: `rusage_info_v4.ri_diskio_bytesread`
///   and `ri_diskio_byteswritten`, as the kernel counts them.
public struct ProcessCounters: Sendable, Hashable {
    public let footprintBytes: Int64
    public let externalBytes: Int64
    public let pageIns: Int64
    public let diskBytesRead: Int64
    public let diskBytesWritten: Int64

    public init(footprintBytes: Int64, externalBytes: Int64, pageIns: Int64,
                diskBytesRead: Int64, diskBytesWritten: Int64) {
        self.footprintBytes = footprintBytes
        self.externalBytes = externalBytes
        self.pageIns = pageIns
        self.diskBytesRead = diskBytesRead
        self.diskBytesWritten = diskBytesWritten
    }

    /// Nil when the kernel would not answer.
    public static func read() -> ProcessCounters? {
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmStatus = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        guard vmStatus == KERN_SUCCESS else { return nil }

        var events = task_events_info_data_t()
        var eventsCount = mach_msg_type_number_t(
            MemoryLayout<task_events_info_data_t>.size / MemoryLayout<natural_t>.size)
        let eventsStatus = withUnsafeMutablePointer(to: &events) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(eventsCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &eventsCount)
            }
        }
        guard eventsStatus == KERN_SUCCESS else { return nil }

        // getrusage(2) fills a `rusage`; the disk byte counters live in the
        // rusage_info_v4 record, which proc_pid_rusage fills for one process.
        // The call goes through ApxelShim, because the iOS SDK has no libproc.h.
        var usage = rusage_info_v4()
        let usageStatus = apxel_rusage_v4(Int32(getpid()), &usage)
        guard usageStatus == 0 else { return nil }
        let v4 = usage

        return ProcessCounters(
            footprintBytes: Int64(bitPattern: vm.phys_footprint),
            externalBytes: Int64(bitPattern: vm.external),
            pageIns: Int64(events.pageins),
            diskBytesRead: Int64(bitPattern: v4.ri_diskio_bytesread),
            diskBytesWritten: Int64(bitPattern: v4.ri_diskio_byteswritten)
        )
    }
}

/// What the device is doing to the process while it is measured.
public struct DeviceConditions: Sendable, Hashable {
    public enum Thermal: String, Sendable, Hashable {
        case nominal, fair, serious, critical, unknown
    }

    public let thermal: Thermal
    public let lowPowerMode: Bool

    public init(thermal: Thermal, lowPowerMode: Bool) {
        self.thermal = thermal
        self.lowPowerMode = lowPowerMode
    }

    public static func read() -> DeviceConditions {
        let state: Thermal = switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        default: .unknown
        }
        return DeviceConditions(thermal: state, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}
