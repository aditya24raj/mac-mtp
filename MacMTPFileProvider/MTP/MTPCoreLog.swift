import Dispatch
import OSLog

/// The MTP core's own loggers, kept separate from `AppLog` so this
/// framework-independent layer never has to reach into `MacMTPApp`.
enum MTPCoreLog {
    static let subsystem = "dev.mac-mtp.core"

    static let backend = Logger(subsystem: subsystem, category: "mtp-backend")
    static let metadataCache = Logger(subsystem: subsystem, category: "metadata-cache")
}

extension DispatchTime {
    /// Milliseconds from `start` to now, for the elapsed-time half of a log
    /// line. Wrapping subtraction because a monotonic clock cannot go
    /// backwards, so the only way this underflows is a bug in the caller.
    static func millisecondsSince(_ start: DispatchTime) -> Int {
        Int((now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000)
    }

    /// Milliseconds from `start` to this instant, for a measurement whose end
    /// was captured before the log line was reached.
    func milliseconds(since start: DispatchTime) -> Int {
        Int((uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000)
    }
}
