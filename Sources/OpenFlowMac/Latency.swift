import Foundation
import OpenFlowCore
import os

/// Timing marks for the "press the shortcut → overlay → microphone" path and for launch.
/// Only labels and millisecond counts are logged, never audio or text.
/// Read them with: log show --last 5m --predicate 'subsystem == "dev.openflow.mac" AND category == "latency"'
enum Latency {
    private static let logger = Logger(subsystem: "dev.openflow.mac", category: "latency")
    nonisolated(unsafe) private static var origin: UInt64 = DispatchTime.now().uptimeNanoseconds

    /// Starts a new measurement. Later `mark` calls report milliseconds since this point.
    static func begin(_ label: String) {
        origin = DispatchTime.now().uptimeNanoseconds
        logger.notice("\(label, privacy: .public) (start)")
    }

    /// A line without a time offset, for events that are not part of a key-press measurement.
    static func note(_ label: String) {
        logger.notice("\(label, privacy: .public)")
    }

    static func mark(_ label: String) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- origin) / 1_000_000
        logger.notice("\(label, privacy: .public) +\(String(format: "%.0f", ms), privacy: .public) ms")
    }

    /// One line per dictation with every stage after the shortcut is released.
    static func stages(_ timings: StageTimings) {
        logger.notice("\(timings.logLine, privacy: .public)")
    }

    /// Milliseconds since the process was created by the system.
    static func sinceProcessStart() -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let started = Double(info.kp_proc.p_un.__p_starttime.tv_sec) + Double(info.kp_proc.p_un.__p_starttime.tv_usec) / 1_000_000
        return (Date().timeIntervalSince1970 - started) * 1000
    }

    static func logLaunch(_ label: String) {
        if let ms = sinceProcessStart() {
            logger.notice("\(label, privacy: .public) \(String(format: "%.0f", ms), privacy: .public) ms after process start")
        }
    }

    /// How long a keyboard event waited before the main thread handled it.
    static func eventLag(timestamp: UInt64) -> Double {
        var base = mach_timebase_info_data_t()
        mach_timebase_info(&base)
        let nowTicks = mach_absolute_time()
        guard nowTicks >= timestamp else { return 0 }
        return Double((nowTicks - timestamp) * UInt64(base.numer) / UInt64(base.denom)) / 1_000_000
    }

    static func logEventLag(_ ms: Double, key: String) {
        logger.notice("\(key, privacy: .public) key event reached the app \(String(format: "%.0f", ms), privacy: .public) ms after it happened")
    }
}
