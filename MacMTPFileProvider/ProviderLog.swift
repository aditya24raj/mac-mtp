import OSLog

enum ProviderLog {
    static let subsystem = "dev.macmtp.prototype"

    static let lifecycle = Logger(subsystem: subsystem, category: "extension")
    static let enumeration = Logger(subsystem: subsystem, category: "enumeration")
    static let lookup = Logger(subsystem: subsystem, category: "lookup")
    static let fetch = Logger(subsystem: subsystem, category: "fetch")
}
