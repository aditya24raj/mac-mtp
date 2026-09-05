import OSLog

/// The app's loggers, named in one place.
///
/// Hardcoded rather than read from `Bundle.main.bundleIdentifier`, so the name
/// a log line carries cannot depend on which bundle happened to load the code.
enum AppLog {
    static let subsystem = "dev.mac-mtp.app"

    static let discovery = Logger(subsystem: subsystem, category: "discovery")
    static let usb = Logger(subsystem: subsystem, category: "usb-hotplug")
    static let browser = Logger(subsystem: subsystem, category: "browser")
}
