import Foundation
import Darwin

nonisolated struct ProcessSample: Identifiable, Sendable {
    let date: Date
    /// Percent of one core (can exceed 100 for multi-threaded JVMs).
    let cpuPercent: Double
    let residentMB: Double
    var id: Date { date }
}

nonisolated struct ProcessSnapshot: Sendable {
    let cpuNanos: UInt64
    let residentBytes: UInt64
}

/// Native CPU time and resident memory of a process, read via libproc.
/// Works for processes of the same user; returns nil otherwise.
nonisolated enum ProcessStats {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func snapshot(pid: Int32) -> ProcessSnapshot? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard result == size else { return nil }

        // CPU times are in Mach absolute time units (not nanoseconds on Apple Silicon).
        let ticks = info.pti_total_user + info.pti_total_system
        let nanos = ticks * UInt64(timebase.numer) / UInt64(max(timebase.denom, 1))
        return ProcessSnapshot(cpuNanos: nanos, residentBytes: info.pti_resident_size)
    }
}
