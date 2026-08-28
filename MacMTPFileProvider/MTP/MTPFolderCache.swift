import Foundation

// One folder's listing as this session read it, and the set of them this
// session is holding. Split out of LibMTPBackend because neither touches
// libmtp: everything here is bookkeeping over what a device read already
// returned.

/// One folder's contents as read in the current session, with the handles that
/// backed them at the time.
struct MTPDirectoryListing: Sendable {
    let items: [MTPItem]
    let handlesByName: [String: UInt32]
    let readAt: Date
    /// Whether every handle the folder reported was described. A listing that
    /// is merely good enough to show is not evidence that anything missing from
    /// it has been deleted.
    let isComplete: Bool

    init(
        items: [MTPItem],
        handlesByName: [String: UInt32],
        readAt: Date = Date(),
        isComplete: Bool = true
    ) {
        self.items = items
        self.handlesByName = handlesByName
        self.readAt = readAt
        self.isComplete = isComplete
    }

    var age: TimeInterval {
        Date().timeIntervalSince(readAt)
    }

    /// This listing with its read time pushed out of every freshness window.
    ///
    /// Used when the device says the folder changed. The items stay, so a
    /// window Finder is already showing keeps its contents and nothing blanks,
    /// but the listing now reads as old — which is what makes the next
    /// enumeration owe a re-read and makes that re-read actually touch USB
    /// instead of being answered from inside the freshness window.
    func backdated() -> MTPDirectoryListing {
        MTPDirectoryListing(
            items: items,
            handlesByName: handlesByName,
            readAt: .distantPast,
            isComplete: isComplete
        )
    }

    /// This listing with one more item in it, keeping the read time so a
    /// created object does not make a stale listing look fresh.
    func inserting(_ item: MTPItem, handle: UInt32) -> MTPDirectoryListing {
        var updated = items.filter { $0.name != item.name }
        updated.append(item)
        updated.sort(by: MTPItem.precedesInFolderListing)
        var handles = handlesByName
        handles[item.name] = handle
        return MTPDirectoryListing(
            items: updated,
            handlesByName: handles,
            readAt: readAt,
            isComplete: isComplete
        )
    }
}

/// Everything this session knows about the folders it has read: their contents,
/// the handles that backed those contents, and the read that is in flight for a
/// folder nobody has an answer for yet.
///
/// One type and one lock, because the two are the same question. A caller that
/// finds no listing has to start a read; a caller that arrives while that read
/// is running has to join it rather than start a second one — Finder issues
/// overlapping enumerations of the same folder, and each used to run its own
/// listing and bulk query. Measured on a 1916-item folder: three concurrent
/// reads of the same contents.
final class MTPFolderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var listingsByFolder: [MTPItemID: MTPDirectoryListing] = [:]
    private var readsInFlight: [MTPItemID: Task<MTPDirectoryListing, Error>] = [:]

    func listing(for folder: MTPItemID) -> MTPDirectoryListing? {
        lock.withLock { listingsByFolder[folder] }
    }

    /// How long ago this folder was read, or `nil` if it is not cached.
    func age(of folder: MTPItemID) -> TimeInterval? {
        lock.withLock { listingsByFolder[folder]?.age }
    }

    func store(_ listing: MTPDirectoryListing, for folder: MTPItemID) {
        lock.withLock { listingsByFolder[folder] = listing }
    }

    /// Returns the read already running for this folder, or starts one. The
    /// second element is `true` only for the caller that started it, which is
    /// the caller responsible for clearing it.
    func read(
        of folder: MTPItemID,
        start: () -> Task<MTPDirectoryListing, Error>
    ) -> (Task<MTPDirectoryListing, Error>, Bool) {
        lock.withLock {
            if let existing = readsInFlight[folder] {
                return (existing, false)
            }
            let task = start()
            readsInFlight[folder] = task
            return (task, true)
        }
    }

    func finishRead(of folder: MTPItemID) {
        _ = lock.withLock { readsInFlight.removeValue(forKey: folder) }
    }

    /// Adds a newly created object to its folder's listing, if that folder has
    /// one. A folder nobody has listed needs nothing: the next read finds it.
    func insert(_ item: MTPItem, handle: UInt32, into folder: MTPItemID) {
        lock.withLock {
            guard let existing = listingsByFolder[folder] else { return }
            listingsByFolder[folder] = existing.inserting(item, handle: handle)
        }
    }

    /// Backdates a folder's listing so it is served but owes a re-read.
    ///
    /// Deliberately not `remove`. Dropping the listing would also drop the
    /// handles it discovered, and a fill part-way through that folder reads its
    /// batches out of exactly this snapshot — so removing it mid-fill would
    /// re-read the device underneath a fill and renumber the offsets it is
    /// working through.
    func markStale(_ folder: MTPItemID) {
        lock.withLock {
            guard let existing = listingsByFolder[folder] else { return }
            listingsByFolder[folder] = existing.backdated()
        }
    }

    /// What every cached listing knows about handles, for resolving an event.
    func handleSnapshots() -> [MTPFolderHandleSnapshot] {
        lock.withLock {
            listingsByFolder.map { folder, listing in
                MTPFolderHandleSnapshot(
                    folder: folder,
                    handlesByName: listing.handlesByName,
                    containerNames: Set(
                        listing.items.filter(\.kind.isContainer).map(\.name)
                    )
                )
            }
        }
    }

    func remove(_ folder: MTPItemID) {
        _ = lock.withLock { listingsByFolder.removeValue(forKey: folder) }
    }

    /// Drops the listings of every folder below `folder`, and of `folder`
    /// itself. Used after a delete or a move, where the identifiers those
    /// listings are filed under no longer name anything.
    func removeSubtree(at folder: MTPItemID) {
        lock.withLock {
            let affected = listingsByFolder.keys.filter {
                $0 == folder || $0.isDescendant(of: folder)
            }
            for key in affected {
                listingsByFolder.removeValue(forKey: key)
            }
        }
    }

    func removeAll() {
        lock.withLock { listingsByFolder.removeAll() }
    }
}
