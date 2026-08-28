import Foundation

/// A change the phone reported on its own.
///
/// Only three PTP events survive translation into something this provider can
/// act on. `ObjectInfoChanged` is not among them: libmtp maps it to
/// `LIBMTP_EVENT_NONE` and discards its parameter, so an object that changed in
/// place arrives with no subject. Measured on a Pixel 6a, a camera capture
/// sends `ObjectAdded`, then `ObjectInfoChanged`, then `ObjectRemoved` and
/// `ObjectAdded` again as the pending file is republished under a new handle —
/// so the pair either side already names the folder and nothing is lost by
/// dropping the one in the middle.
///
/// `DEVICE_PROPERTY_CHANGED` is dropped for a different reason: a phone
/// charging over USB sends one every half minute or so for battery level
/// (`0x5001`), and it says nothing about the file hierarchy.
enum MTPDeviceEvent: Equatable, Sendable {
    case objectAdded(handle: UInt32)
    case objectRemoved(handle: UInt32)
    /// A storage was mounted or unmounted. Which one is not reported in a form
    /// worth trusting, so this only says the storage list is worth re-reading.
    case storageChanged
}

/// Collects events until something is in a position to act on them.
///
/// libmtp delivers an event from whichever thread is running libusb's event
/// loop at the time. Usually that is this backend's pump, but during a download
/// it is the scheduler thread part-way through a blocking bulk transfer, so
/// appending here has to be safe from anywhere and must never touch the device.
///
/// The bound matters because a burst is not hypothetical: copying a few
/// thousand files onto the phone from somewhere else produces one event each.
/// Past the limit the individual handles stop being worth keeping — every
/// cached folder is going to be re-read anyway — so they are dropped and the
/// overflow is reported instead.
final class MTPDeviceEventQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [MTPDeviceEvent] = []
    private var overflowed = false
    private let limit: Int

    init(limit: Int = MTPTuning.eventQueueLimit) {
        self.limit = limit
    }

    /// What a drain found: the events themselves, or word that there were too
    /// many to keep.
    struct Batch: Equatable, Sendable {
        var events: [MTPDeviceEvent]
        /// Every cached folder should be re-read: more events arrived than the
        /// queue was willing to hold, so the ones it has are not the whole story.
        var overflowed: Bool

        var isEmpty: Bool { events.isEmpty && !overflowed }
    }

    func append(_ event: MTPDeviceEvent) {
        lock.withLock {
            guard pending.count < limit else {
                overflowed = true
                return
            }
            pending.append(event)
        }
    }

    func drain() -> Batch {
        lock.withLock {
            let batch = Batch(events: pending, overflowed: overflowed)
            pending.removeAll(keepingCapacity: true)
            overflowed = false
            return batch
        }
    }
}

/// What one cached folder listing contributes to resolving an event's handle.
///
/// Events name objects by handle, and this provider deliberately does not
/// identify anything by handle — the responder renumbers them. A handle is only
/// meaningful against the listing that discovered it, which is what this is.
struct MTPFolderHandleSnapshot: Sendable, Equatable {
    let folder: MTPItemID
    /// The handles this folder's listing discovered, by child name.
    let handlesByName: [String: UInt32]
    /// Which of those children are containers, so a handle can be recognised as
    /// naming a folder rather than a file.
    let containerNames: Set<String>

    init(folder: MTPItemID, handlesByName: [String: UInt32], containerNames: Set<String>) {
        self.folder = folder
        self.handlesByName = handlesByName
        self.containerNames = containerNames
    }
}

/// An object the device says appeared, along with where it says it lives.
///
/// The parent has to come from the device because a new object is by definition
/// in no listing yet. A removed object needs no equivalent: it was in a listing
/// or this provider never knew about it.
struct MTPAddedObject: Sendable, Equatable {
    let handle: UInt32
    let parentHandle: UInt32
    let storageID: UInt32
    /// The parent's identifier, when the handle alone could not be matched
    /// against a cached listing and the device was asked to name the chain
    /// instead.
    ///
    /// This is what lets an event be acted on after the extension has been
    /// restarted underneath an open Finder window: nothing is cached, so no
    /// handle matches anything, but the device will still describe an object it
    /// has just announced. Measured on a Pixel 6a from a session that had
    /// listed only the storage root — `.pending-…jpg` → `Camera` → `DCIM` →
    /// root, in 97 ms cold and 25 ms warm.
    let parentPath: MTPItemID?

    init(
        handle: UInt32,
        parentHandle: UInt32,
        storageID: UInt32,
        parentPath: MTPItemID? = nil
    ) {
        self.handle = handle
        self.parentHandle = parentHandle
        self.storageID = storageID
        self.parentPath = parentPath
    }
}

/// Works out which folders a batch of device events invalidates.
///
/// Deliberately free of both libmtp and File Provider: everything it needs has
/// already been read off the device by the time it runs.
enum MTPEventFolderResolution {
    /// The parent handle a responder *reports* for an object sitting directly
    /// in a storage root.
    ///
    /// A depth-one property query reports root children with `ParentObject` 0,
    /// and `LIBMTP_Get_Filemetadata` agrees. This is not the value the device
    /// *accepts* when creating an object at a storage root — that is
    /// `LibMTPBackend.writeRootParentSentinel`, which is `UInt32.max`. The two
    /// are deliberately named apart because they are both "the storage root"
    /// and substituting one for the other fails in a way that looks like a
    /// device fault. See the note on creation in the README.
    static let reportedRootParent: UInt32 = 0

    /// The folders whose cached listings no longer describe the device.
    ///
    /// Only cached folders are ever returned. A change somewhere nobody has
    /// looked costs nothing to ignore: the first listing of that folder reads
    /// the device anyway.
    static func foldersToRefresh(
        added: [MTPAddedObject],
        removed: [UInt32],
        storageChanged: Bool,
        snapshots: [MTPFolderHandleSnapshot],
        storageRoots: [UInt32: MTPItemID]
    ) -> Set<MTPItemID> {
        var folders: Set<MTPItemID> = []

        if storageChanged {
            // The storage list itself changed, so every root is suspect. Their
            // contents are not, beyond what the other events already say.
            folders.formUnion(storageRoots.values)
        }

        for object in added {
            // A path the device spelled out beats anything inferred from a
            // handle, and it is the only thing available when no listing is
            // cached.
            if let parentPath = object.parentPath {
                folders.insert(parentPath)
                continue
            }
            if object.parentHandle == reportedRootParent {
                if let root = storageRoots[object.storageID] {
                    folders.insert(root)
                }
                continue
            }
            if let folder = folder(named: object.parentHandle, in: snapshots) {
                folders.insert(folder)
            }
        }

        for handle in removed {
            if let folder = folder(containing: handle, in: snapshots) {
                folders.insert(folder)
            }
            // A removed folder invalidates its own listing too, and every
            // listing below it: those identifiers name nothing now.
            if let folder = folder(named: handle, in: snapshots) {
                folders.insert(folder)
            }
        }

        return folders
    }

    /// The cached folder whose listing holds `handle` as one of its children.
    static func folder(
        containing handle: UInt32,
        in snapshots: [MTPFolderHandleSnapshot]
    ) -> MTPItemID? {
        for snapshot in snapshots where snapshot.handlesByName.values.contains(handle) {
            return snapshot.folder
        }
        return nil
    }

    /// The folder that `handle` itself names, if a cached listing describes a
    /// container by that handle.
    static func folder(
        named handle: UInt32,
        in snapshots: [MTPFolderHandleSnapshot]
    ) -> MTPItemID? {
        for snapshot in snapshots {
            for (name, childHandle) in snapshot.handlesByName
            where childHandle == handle && snapshot.containerNames.contains(name) {
                return snapshot.folder.appending(name)
            }
        }
        return nil
    }
}

/// Decides when a folder the device reported gets one more look.
///
/// A new object is not enumerable the instant the device announces it, so a
/// re-read prompted by an event can legitimately find nothing and still be
/// about something real. One retry covers that. The termination rule is the
/// whole point of having this as a type: the retry itself must not renew the
/// budget, because "found nothing" is exactly the condition that schedules a
/// retry, and a retry that renews would re-read the folder every few seconds
/// for as long as the phone stayed plugged in.
final class MTPRefreshRetryPolicy: @unchecked Sendable {
    private struct Entry {
        var generation: Int
        var mayRetry: Bool
    }

    private let lock = NSLock()
    private var entries: [MTPItemID: Entry] = [:]

    /// Records that these folders are about to be re-read on the device's word.
    ///
    /// `allowsRetry` is false when this report *is* a retry. Every report bumps
    /// the folder's generation, which is how a retry scheduled earlier learns
    /// it has been overtaken by a newer event.
    func report(_ folders: Set<MTPItemID>, allowsRetry: Bool = true) {
        lock.withLock {
            for folder in folders {
                let generation = (entries[folder]?.generation ?? 0) + 1
                entries[folder] = Entry(generation: generation, mayRetry: allowsRetry)
            }
        }
    }

    /// What a finished re-read means: the generation to schedule a retry
    /// against, or `nil` when the folder is done with.
    func outcome(of folder: MTPItemID, foundChanges: Bool) -> Int? {
        lock.withLock {
            guard let entry = entries[folder] else { return nil }
            guard !foundChanges, entry.mayRetry else {
                entries.removeValue(forKey: folder)
                return nil
            }
            entries[folder] = Entry(generation: entry.generation, mayRetry: false)
            return entry.generation
        }
    }

    /// Whether a retry scheduled against `generation` still describes the
    /// latest thing asked of this folder.
    func isCurrent(_ folder: MTPItemID, generation: Int) -> Bool {
        lock.withLock { entries[folder]?.generation == generation }
    }

    func removeAll() {
        lock.withLock { entries.removeAll() }
    }
}
