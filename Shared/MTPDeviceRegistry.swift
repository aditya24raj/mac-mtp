import Foundation

enum MTPDeviceRegistryError: LocalizedError, Sendable {
    case missingAppGroupIdentifier
    case unavailableAppGroupContainer(String)

    var errorDescription: String? {
        switch self {
        case .missingAppGroupIdentifier:
            "The MTP App Group identifier is missing from the bundle configuration."
        case let .unavailableAppGroupContainer(identifier):
            "The shared App Group container is unavailable for \(identifier)."
        }
    }
}

struct MTPDeviceRegistry: Sendable {
    /// How long a metadata snapshot may survive without being cleared by the
    /// events that normally clear it.
    ///
    /// A snapshot is an index of a phone's file tree — every browsed folder and
    /// file name, with sizes and dates — held in the clear in the App Group
    /// container. It exists only to answer `enumerator(for:)` synchronously
    /// after macOS relaunches the extension, which happens inside a single
    /// connected session, so unplugging the phone or quitting the app disposes
    /// of it. This bound is what covers the case where neither ran: a crash, a
    /// force quit, or a machine that lost power. Expiring one costs a single
    /// cold browse, which is why the window is short rather than generous.
    static let metadataSnapshotLifetime: TimeInterval = 24 * 60 * 60

    private let directoryURL: URL

    init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    static func live(bundle: Bundle = .main) throws -> MTPDeviceRegistry {
        guard let identifier = bundle.object(forInfoDictionaryKey: "MTPAppGroup") as? String,
              !identifier.isEmpty
        else {
            throw MTPDeviceRegistryError.missingAppGroupIdentifier
        }
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: identifier
        ) else {
            throw MTPDeviceRegistryError.unavailableAppGroupContainer(identifier)
        }
        return MTPDeviceRegistry(
            directoryURL: containerURL.appendingPathComponent("DeviceRegistry", isDirectory: true)
        )
    }

    /// Descriptors of the devices currently connected.
    ///
    /// This file carries a phone's serial number, so it is held to the same
    /// lifetime as a metadata snapshot: an unplug drops the device from it, a
    /// quit deletes it, and the launch sweep expires one that outlived both.
    private var devicesURL: URL {
        directoryURL.appendingPathComponent("devices.json", isDirectory: false)
    }

    /// Every reader honours the lifetime, not just the launch sweep, so an
    /// expired file cannot be resolved by an extension the system launches
    /// before the app next runs. `touchDevices` keeps a connected device's
    /// descriptors current, so this only refuses a file nothing has seen
    /// connected for a day — by which point the device is not here.
    func loadDevices(
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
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
    /// left plugged in for days would carry a modification date saying nothing
    /// had touched it since. The launch sweep reads that date to decide what
    /// has outlived its purpose, so it has to mean "last seen connected" rather
    /// than "last edited" — otherwise the sweep would delete the descriptor of
    /// a device that is connected right now, out from under a live extension.
    func touchDevices(now: Date = Date()) throws {
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return }
        try FileManager.default.setAttributes(
            [.modificationDate: now],
            ofItemAtPath: devicesURL.path
        )
    }

    /// Discards every saved descriptor. Called on quit, where the domains are
    /// going away and nothing is left to resolve one for.
    func removeAllDevices() throws {
        guard FileManager.default.fileExists(atPath: devicesURL.path) else { return }
        try FileManager.default.removeItem(at: devicesURL)
    }

    /// Deletes the saved descriptors if they were last seen connected longer
    /// ago than `lifetime`, and reports whether they went.
    @discardableResult
    func removeExpiredDevices(
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
        now: Date = Date()
    ) throws -> Bool {
        guard FileManager.default.fileExists(atPath: devicesURL.path),
              Self.isExpired(devicesURL, olderThan: lifetime, now: now)
        else { return false }
        try FileManager.default.removeItem(at: devicesURL)
        return true
    }

    func device(forDomainIdentifier identifier: String) throws -> MTPDeviceDescriptor? {
        try loadDevices().first { $0.domainIdentifierRawValue == identifier }
    }

    private var metadataDirectoryURL: URL {
        directoryURL.appendingPathComponent("Metadata", isDirectory: true)
    }

    func metadataSnapshotURL(for device: MTPDeviceDescriptor) -> URL {
        metadataSnapshotURL(forStableID: device.stableID)
    }

    func metadataSnapshotURL(forStableID stableID: String) -> URL {
        // v2 identifies items by path. Earlier snapshots stored MTP object
        // handles, which this device renumbers and reuses, so they must be
        // discarded rather than read.
        //
        // v3 stores only the fields an identifier cannot supply. A v2 record
        // repeated the storage, the parent path and the name, all of which are
        // recoverable from the identifier itself, and the parent alone was a
        // second full path string per item. Older files are discarded rather
        // than migrated: the snapshot is a cache, so the cost of ignoring one
        // is a single cold browse.
        metadataDirectoryURL
            .appendingPathComponent(stableID + "-v3.json", isDirectory: false)
    }

    /// Discards every device's metadata snapshot.
    ///
    /// Called when the app tears its domains down on quit. A snapshot only
    /// exists to answer `enumerator(for:)` synchronously after macOS relaunches
    /// the extension, which happens while a domain is alive. Once the domains
    /// are gone the file cannot be asked for again, and what it would describe
    /// on a later launch is a phone that may have changed in the meantime.
    func removeAllMetadata() throws {
        guard FileManager.default.fileExists(atPath: metadataDirectoryURL.path) else { return }
        try FileManager.default.removeItem(at: metadataDirectoryURL)
    }

    /// Discards one device's metadata snapshot.
    ///
    /// Called when that device's domain goes away — an unplug, or a Finder
    /// reset — because the snapshot describes a phone that is no longer here to
    /// be browsed. Removing a file that was never written is not an error.
    func removeMetadata(forStableID stableID: String) throws {
        let url = metadataSnapshotURL(forStableID: stableID)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    /// Deletes every snapshot last written longer ago than `lifetime`, and
    /// reports how many went.
    ///
    /// Swept at app launch rather than only when a snapshot is read, because a
    /// snapshot nobody reads is exactly the one that outlives its purpose: the
    /// extension only runs when Finder touches a domain, so an expired file for
    /// a phone that never comes back would otherwise sit there indefinitely.
    @discardableResult
    func removeExpiredMetadata(
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
        now: Date = Date()
    ) throws -> Int {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: metadataDirectoryURL.path) else { return 0 }
        let urls = try fileManager.contentsOfDirectory(
            at: metadataDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )
        var removed = 0
        for url in urls where Self.isExpired(url, olderThan: lifetime, now: now) {
            try? fileManager.removeItem(at: url)
            removed += 1
        }
        return removed
    }

    /// Whether a snapshot file is past its lifetime.
    ///
    /// A file whose modification date cannot be read is treated as expired. The
    /// alternative — keeping what cannot be dated — would let an unreadable
    /// attribute preserve the file forever, and the cost of being wrong here is
    /// one cold browse.
    static func isExpired(
        _ url: URL,
        olderThan lifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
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
