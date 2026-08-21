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

    func loadDevices() throws -> [MTPDeviceDescriptor] {
        let url = directoryURL.appendingPathComponent("devices.json", isDirectory: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([MTPDeviceDescriptor].self, from: Data(contentsOf: url))
    }

    func saveDevices(_ devices: [MTPDeviceDescriptor]) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(devices).write(
            to: directoryURL.appendingPathComponent("devices.json", isDirectory: false),
            options: .atomic
        )
    }

    func device(forDomainIdentifier identifier: String) throws -> MTPDeviceDescriptor? {
        try loadDevices().first { $0.domainIdentifierRawValue == identifier }
    }

    private var metadataDirectoryURL: URL {
        directoryURL.appendingPathComponent("Metadata", isDirectory: true)
    }

    func metadataSnapshotURL(for device: MTPDeviceDescriptor) -> URL {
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
            .appendingPathComponent(device.stableID + "-v3.json", isDirectory: false)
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
}
