import OSLog

/// The containing app's loggers, named in one place.
///
/// Deliberately a different subsystem from the extension's `FSKitLog`: they
/// are separate processes doing separate jobs, and `log stream` on one of them
/// should not pull in the other. Hardcoded rather than read from
/// `Bundle.main.bundleIdentifier`, so the name a log line carries cannot depend
/// on which bundle happened to load the code.
enum AppLog {
    static let subsystem = "dev.mac-mtp.app"

    static let discovery = Logger(subsystem: subsystem, category: "discovery")
    static let usb = Logger(subsystem: subsystem, category: "usb-hotplug")
    static let mount = Logger(subsystem: subsystem, category: "mount")
}
