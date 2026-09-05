import Foundation

extension MTPDeviceDiscoveryController: DeviceAccessCoordinator {}

/// Connecting to a real device, kept apart from `FileBrowserSession.swift` so
/// that file can compile without `LibMTPBackend`/`MTPDeviceSession` — and
/// therefore without libmtp — for use by `MacMTPTests` against
/// `FakeMTPBackend`.
extension FileBrowserSession {
    static func start(
        for device: MTPDeviceDescriptor,
        discoveryController: MTPDeviceDiscoveryController
    ) async throws -> FileBrowserSession {
        let descriptor = try await MTPDeviceSession.connect(selector: device.stableID)
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let backend = LibMTPBackend(
            device: descriptor,
            metadataSnapshotURL: cacheRoot
                .appendingPathComponent("MTPMetadata", isDirectory: true)
                .appendingPathComponent(descriptor.stableID + "-browser-v1.json")
        )
        discoveryController.setDeviceAccessSuspended(true)
        let session = FileBrowserSession(
            device: descriptor,
            backend: backend,
            discoveryController: discoveryController
        )
        await session.load()
        return session
    }
}
