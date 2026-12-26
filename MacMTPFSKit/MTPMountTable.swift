import Foundation

/// The volumes this extension process has loaded, keyed by device.
///
/// One `MTPFileSystem` serves every resource the system hands this process, so
/// a second phone mounts through the same object as the first. Holding that
/// state in a single slot let the second load overwrite the first: the first
/// volume kept running with nothing able to reach it, and either resource's
/// unload tore down whichever device happened to be current. A table is that
/// state done properly, and it is kept out of `MTPFileSystem` so its lifecycle
/// can be exercised without a phone attached.
final class MTPMountTable: @unchecked Sendable {
    private struct Entry {
        let volume: MTPVolume
        /// The resource this volume was loaded from. Held so that unloading can
        /// identify the mount by object identity rather than by re-reading a
        /// carrier image that may already be detached by then.
        let resource: AnyObject
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var loadsInFlight: [String: Task<MTPVolume, Error>] = [:]

    var isEmpty: Bool { lock.withLock { entries.isEmpty } }

    /// The devices currently mounted, in a stable order.
    var selectors: [String] { lock.withLock { entries.keys.sorted() } }

    func volume(for selector: String) -> MTPVolume? {
        lock.withLock { entries[selector]?.volume }
    }

    /// The volume for a device, running `connect` if this is its first mount.
    ///
    /// Two loads of the same device share one volume, and so one libmtp
    /// session: the process keeps a single handle per device, so a second
    /// backend over it would only queue behind the first. Two loads of
    /// different devices get separate entries, which is the point of the table.
    func volume(
        for selector: String,
        resource: AnyObject,
        connect: @escaping @Sendable () async throws -> MTPVolume
    ) async throws -> MTPVolume {
        // Deciding between an existing volume, a load already running, and a
        // new load has to happen under one lock, or two mounts of one device
        // race into two sessions for it.
        let (load, isOwner) = lock.withLock { () -> (Task<MTPVolume, Error>, Bool) in
            if let existing = entries[selector] {
                return (Task { existing.volume }, false)
            }
            if let inFlight = loadsInFlight[selector] {
                return (inFlight, false)
            }
            let load = Task { try await connect() }
            loadsInFlight[selector] = load
            return (load, true)
        }
        guard isOwner else { return try await load.value }

        do {
            let volume = try await load.value
            lock.withLock {
                loadsInFlight.removeValue(forKey: selector)
                entries[selector] = Entry(volume: volume, resource: resource)
            }
            return volume
        } catch {
            _ = lock.withLock { loadsInFlight.removeValue(forKey: selector) }
            throw error
        }
    }

    /// Takes out the volume loaded from `resource`, if this table holds it.
    ///
    /// A resource this table does not know leaves every mount alone. Guessing
    /// at the intended one would mean unloading a device that is still in use,
    /// which is the failure this table exists to prevent.
    func removeVolume(loadedFrom resource: AnyObject) -> MTPVolume? {
        lock.withLock {
            guard let selector = entries.first(where: { $0.value.resource === resource })?.key
            else { return nil }
            return entries.removeValue(forKey: selector)?.volume
        }
    }

    /// Takes out a device's volume, whatever resource it was loaded from.
    @discardableResult
    func removeVolume(for selector: String) -> MTPVolume? {
        lock.withLock { entries.removeValue(forKey: selector)?.volume }
    }
}
