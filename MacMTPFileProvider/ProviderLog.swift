import Dispatch
import OSLog

enum ProviderLog {
    static let subsystem = "dev.macmtp.prototype"

    static let lifecycle = Logger(subsystem: subsystem, category: "extension")
    static let enumeration = Logger(subsystem: subsystem, category: "enumeration")
    static let lookup = Logger(subsystem: subsystem, category: "lookup")
    static let fetch = Logger(subsystem: subsystem, category: "fetch")
    static let backend = Logger(subsystem: subsystem, category: "mtp-backend")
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
