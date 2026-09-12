@preconcurrency import FSKit
import Foundation

final class MTPFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private let lock = NSLock()
    private var loadedVolume: MTPVolume?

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
                let volume = MTPVolume(
                    descriptor: descriptor,
                    backend: backend,
                    presenceMonitorFactory: { descriptor, onDisconnect in
                        MTPDevicePresenceMonitor(
                            descriptor: descriptor,
                            onDisconnect: onDisconnect
                        )
                    },
                    onDisconnect: { [weak self] in
                        self?.containerStatus = .notReady(status: POSIXError(.ENXIO))
                    }
                )
                lock.withLock { loadedVolume = volume }
                containerStatus = .ready
                reply(volume, nil)
            } catch {
                reply(nil, MTPFSError.bridge(error))
            }
        }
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
        let volume = lock.withLock {
            let volume = loadedVolume
            loadedVolume = nil
            return volume
        }
        volume?.invalidate()
        containerStatus = .notReady(status: POSIXError(.ENOTCONN))
        reply(nil)
    }
}
