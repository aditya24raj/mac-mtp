@preconcurrency import FSKit
import Foundation

final class MTPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    /// Every resource this extension process loads arrives at this one object,
    /// so a second phone is a second entry here rather than a replacement for
    /// the first. See `MTPMountTable`.
    private let mounts = MTPMountTable()

    func probeResource(
        resource: FSResource,
        replyHandler reply: @escaping @Sendable (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let selector = try? deviceSelector(for: resource) else {
            reply(.notRecognized, nil)
            return
        }
        reply(
            .usable(
                name: "Mac MTP",
                containerID: FSContainerIdentifier(uuid: MTPVolumeIdentity.make(for: selector))
            ),
            nil
        )
    }

    func loadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable (FSVolume?, (any Error)?) -> Void
    ) {
        let selector: String
        do {
            selector = try deviceSelector(for: resource)
        } catch {
            reply(nil, error)
            return
        }

        Task {
            do {
                let volume = try await mounts.volume(for: selector, resource: resource) {
                    try await Self.connect(
                        selector: selector,
                        onDisconnect: { [weak self = self] in self?.forget(selector) }
                    )
                }
                refreshContainerStatus(whenEmpty: .ENOTCONN)
                reply(volume, nil)
            } catch {
                reply(nil, MTPFSError.bridge(error))
            }
        }
    }

    private static func connect(
        selector: String,
        onDisconnect: @escaping @Sendable () -> Void
    ) async throws -> MTPVolume {
        let descriptor = try await MTPDeviceSession.connect(selector: selector)
        let cacheRoot = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        let backend = LibMTPBackend(
            device: descriptor,
            metadataSnapshotURL: cacheRoot
                .appendingPathComponent("MTPMetadata", isDirectory: true)
                .appendingPathComponent(descriptor.stableID + "-fskit-v1.json")
        )
        return MTPVolume(
            descriptor: descriptor,
            backend: backend,
            presenceMonitorFactory: { descriptor, onDisconnect in
                MTPDevicePresenceMonitor(
                    descriptor: descriptor,
                    onDisconnect: onDisconnect
                )
            },
            onDisconnect: onDisconnect
        )
    }

    /// Drops a device whose cable went away. The volume has already invalidated
    /// itself by the time this runs, so what is left is to stop holding it and
    /// to reconsider the container, which the other phones still need.
    private func forget(_ selector: String) {
        mounts.removeVolume(for: selector)
        refreshContainerStatus(whenEmpty: .ENXIO)
    }

    /// `containerStatus` belongs to the file system rather than to any one
    /// volume, so it can only report the aggregate: ready while a device is
    /// still mounted, and not ready once the last one is gone. One phone being
    /// unplugged used to take every other mount down with it.
    private func refreshContainerStatus(whenEmpty empty: POSIXErrorCode) {
        containerStatus = mounts.isEmpty ? .notReady(status: POSIXError(empty)) : .ready
    }

    // Only recognize our tagged carrier images, never arbitrary attached disks.
    private func deviceSelector(for resource: FSResource) throws -> String {
        let selector: String
        if let url = resource as? FSGenericURLResource,
           url.url.scheme?.lowercased() == "macmtp", let host = url.url.host {
            selector = host
        } else if let disk = resource as? FSBlockDeviceResource {
            var bytes = [UInt8](repeating: 0, count: 4096)
            let count = try bytes.withUnsafeMutableBytes {
                try disk.read(into: $0, startingAt: 0, length: $0.count)
            }
            guard count == bytes.count else { throw POSIXError(.EINVAL) }
            selector = try MTPMountContract.stableID(fromCarrierHeader: Data(bytes))
        } else {
            throw POSIXError(.EINVAL)
        }
        guard MTPMountContract.validate(stableID: selector) else {
            throw POSIXError(.EINVAL)
        }
        return selector
    }

    func unloadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        // Identify the mount by the resource it was loaded from. Re-deriving
        // the selector reads the carrier image, and by unload time that image
        // can already be detached — which is exactly the moment when tearing
        // down some other phone's volume would be hardest to notice. The
        // re-derived selector is only a fallback for a resource this process
        // did not load through `loadResource`.
        let volume = mounts.removeVolume(loadedFrom: resource)
            ?? (try? deviceSelector(for: resource)).flatMap { mounts.removeVolume(for: $0) }
        volume?.invalidate()
        refreshContainerStatus(whenEmpty: .ENOTCONN)
        reply(nil)
    }
}
