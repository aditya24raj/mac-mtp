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

    func metadataSnapshotURL(for device: MTPDeviceDescriptor) -> URL {
        // v2 identifies items by path. Earlier snapshots stored MTP object
        // handles, which this device renumbers and reuses, so they must be
        // discarded rather than read.
        directoryURL
            .appendingPathComponent("Metadata", isDirectory: true)
            .appendingPathComponent(device.stableID + "-v2.json", isDirectory: false)
    }
}
