@preconcurrency import FSKit
import Foundation
import CryptoKit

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
                containerID: FSContainerIdentifier(uuid: Self.identity(for: selector))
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
            guard count == bytes.count,
                  let header = String(bytes: bytes.prefix(while: { $0 != 0 }), encoding: .utf8),
                  header.hasPrefix("MACMTP-CARRIER-V1\n") else {
                throw POSIXError(.EINVAL)
            }
            selector = String(header.dropFirst("MACMTP-CARRIER-V1\n".count))
        } else {
            throw POSIXError(.EINVAL)
        }
        guard selector.range(of: #"^mtp-[0-9a-f]{16,64}$"#, options: .regularExpression) != nil else {
            throw POSIXError(.EINVAL)
        }
        return selector
    }

    static func identity(for selector: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(("macmtp-volume-v1:" + selector).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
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

enum MTPFSError {
    static func posix(_ code: POSIXErrorCode) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue))
    }

    static func bridge(_ error: any Error) -> NSError {
        if error is CancellationError { return posix(.ENXIO) }
        if let error = error as? POSIXError { return error as NSError }
        guard let error = error as? MTPBackendError else { return error as NSError }
        switch error {
        case .itemNotFound:
            return posix(.ENOENT)
        case .notAContainer:
            return posix(.ENOTDIR)
        case .contentsUnavailable:
            return posix(.EISDIR)
        case .nameInUse:
            return posix(.EEXIST)
        case .containerNotEmpty:
            return posix(.ENOTEMPTY)
        case .writeUnsupported:
            return posix(.EROFS)
        case .deviceUnavailable:
            return posix(.ENXIO)
        case .operationFailed:
            return posix(.EIO)
        }
    }
}
