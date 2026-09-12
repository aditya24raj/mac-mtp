import Foundation

/// One coherent directory generation and the handles that backed it.
struct MTPDirectoryListing: Sendable {
    let items: [MTPItem]
    let handlesByName: [String: UInt32]
    let readAt: Date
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

    var age: TimeInterval { Date().timeIntervalSince(readAt) }
}

/// Stores directory snapshots and shares an in-flight device read among all
/// callers asking for the same folder.
final class MTPFolderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var listingsByFolder: [MTPItemID: MTPDirectoryListing] = [:]
    private var readsInFlight: [MTPItemID: Task<MTPDirectoryListing, Error>] = [:]

    func listing(for folder: MTPItemID) -> MTPDirectoryListing? {
        lock.withLock { listingsByFolder[folder] }
    }

    func store(_ listing: MTPDirectoryListing, for folder: MTPItemID) {
        lock.withLock { listingsByFolder[folder] = listing }
    }

    func read(
        of folder: MTPItemID,
        start: () -> Task<MTPDirectoryListing, Error>
    ) -> (Task<MTPDirectoryListing, Error>, Bool) {
        lock.withLock {
            if let existing = readsInFlight[folder] { return (existing, false) }
            let task = start()
            readsInFlight[folder] = task
            return (task, true)
        }
    }

    func finishRead(of folder: MTPItemID) {
        _ = lock.withLock { readsInFlight.removeValue(forKey: folder) }
    }

    func remove(_ folder: MTPItemID) {
        _ = lock.withLock { listingsByFolder.removeValue(forKey: folder) }
    }

    func removeAll() {
        lock.withLock { listingsByFolder.removeAll() }
    }
}

