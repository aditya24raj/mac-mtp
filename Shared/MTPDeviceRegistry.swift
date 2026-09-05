import Foundation

enum MTPDeviceRegistryError: LocalizedError, Sendable {
    case unavailableApplicationSupportContainer

    var errorDescription: String? {
        switch self {
        case .unavailableApplicationSupportContainer:
            "The application support container is unavailable."
        }
    }
}

struct MTPDeviceRegistry: Sendable {
    /// Cached discovery data only bridges periods when an open
    /// `FileBrowserSession` owns the MTP interface and the host cannot reopen
    /// it.
    static let deviceSnapshotLifetime: TimeInterval = 24 * 60 * 60

    private let directoryURL: URL

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    static func live(bundle: Bundle = .main) throws -> MTPDeviceRegistry {
        guard let containerURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw MTPDeviceRegistryError.unavailableApplicationSupportContainer
        }
        let owner = bundle.bundleIdentifier ?? "dev.mac-mtp.app"
        return MTPDeviceRegistry(
            directoryURL: containerURL
                .appendingPathComponent(owner, isDirectory: true)
                .appendingPathComponent("DeviceRegistry", isDirectory: true)
        )
    }

    /// Descriptors of the devices currently connected.
    ///
    /// This file carries a phone's serial number, so it is short-lived. A scan
    /// drops disconnected devices and every reader expires an abandoned file.
    private var devicesURL: URL {
        directoryURL.appendingPathComponent("devices.json", isDirectory: false)
    }

    /// Every reader honours the lifetime. `touchDevices` keeps a connected
    /// device current, so this only refuses data nothing has seen for a day.
    func loadDevices(
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.deviceSnapshotLifetime,
        now: Date = Date()
    ) throws -> [MTPDeviceDescriptor] {
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return [] }
        guard !Self.isExpired(devicesURL, olderThan: lifetime, now: now) else {
            try? FileManager.default.removeItem(at: devicesURL)
            return []
        }
        return try JSONDecoder().decode(
            [MTPDeviceDescriptor].self,
            from: Data(contentsOf: devicesURL)
        )
    }

    func saveDevices(_ devices: [MTPDeviceDescriptor]) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(devices).write(to: devicesURL, options: .atomic)
    }

    /// Records that the saved devices were seen connected just now.
    ///
    /// The file is only rewritten when the device list *changes*, so a phone
    /// left plugged in for days would otherwise carry an obsolete modification
    /// date. It must mean "last seen connected", not "last edited".
    func touchDevices(now: Date = Date()) throws {
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return }
        try FileManager.default.setAttributes(
            [.modificationDate: now],
            ofItemAtPath: devicesURL.path
        )
    }

    /// Discards every saved descriptor.
    func removeAllDevices() throws {
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return }
        try FileManager.default.removeItem(at: devicesURL)
    }

    /// Deletes the saved descriptors if they were last seen connected longer
    /// ago than `lifetime`, and reports whether they went.
    @discardableResult
    func removeExpiredDevices(
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.deviceSnapshotLifetime,
        now: Date = Date()
    ) throws -> Bool {
        guard FileManager.default.fileExists(atPath: devicesURL.path),
              Self.isExpired(devicesURL, olderThan: lifetime, now: now)
        else { return false }
        try FileManager.default.removeItem(at: devicesURL)
        return true
    }

    private static func isExpired(
        _ url: URL,
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.deviceSnapshotLifetime,
        now: Date = Date()
    ) -> Bool {
        guard let modified = try? url.resourceValues(
            forKeys: [.contentModificationDateKey]
        ).contentModificationDate else {
            return true
        }
        return now.timeIntervalSince(modified) > lifetime
    }
}
