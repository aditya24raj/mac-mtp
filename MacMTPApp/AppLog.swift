import OSLog

/// The containing app's loggers, named in one place.
///
/// Deliberately a different subsystem from the extension's `ProviderLog`: they
/// are separate processes doing separate jobs, and `log stream` on one of them
/// should not pull in the other. Hardcoded rather than read from
/// `Bundle.main.bundleIdentifier`, so the name a log line carries cannot depend
/// on which bundle happened to load the code.
enum AppLog {
    static let subsystem = "dev.mac-mtp.app"

    static let domains = Logger(subsystem: subsystem, category: "file-provider-domain")
    static let discovery = Logger(subsystem: subsystem, category: "discovery")
    static let usb = Logger(subsystem: subsystem, category: "usb-hotplug")
    static let transfers = Logger(subsystem: subsystem, category: "transfers")
}
