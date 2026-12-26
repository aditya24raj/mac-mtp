import Foundation

/// How much of what a folder reported one listing generation accounts for.
///
/// A directory enumeration is a claim about everything a folder holds, so a
/// read that left objects out cannot be served as one without hiding files
/// that are really on the phone. The two incomplete cases differ in whether
/// the size of the omission is known, and that is what decides whether the
/// generation is still worth showing.
enum MTPListingCoverage: Sendable, Equatable {
    /// Every handle the folder reported is described in this listing.
    case complete
    /// Every reported handle was attempted, and this many still could not be
    /// described. There is nothing further to show for them.
    case undescribedObjects(Int)
    /// The read stopped before attempting every reported handle, so how much
    /// of the folder is absent is unknown. It may be nearly all of it.
    case abandoned(described: Int, reported: Int)

    /// Classifies a finished device read of a folder.
    ///
    /// `attemptedEveryHandle` is what separates the two incomplete cases: a
    /// read that reached every handle knows exactly what it is missing, and a
    /// read that gave up part-way does not.
    static func of(
        undescribedCount: Int,
        describedCount: Int,
        reportedCount: Int,
        attemptedEveryHandle: Bool
    ) -> MTPListingCoverage {
        guard attemptedEveryHandle else {
            return .abandoned(described: describedCount, reported: reportedCount)
        }
        guard undescribedCount > 0 else { return .complete }
        return .undescribedObjects(undescribedCount)
    }

    var isComplete: Bool { self == .complete }

    /// Whether this generation may be handed to FSKit as a folder's contents.
    ///
    /// Objects that no metadata read can describe, not even a second one, are
    /// objects no listing could ever name; refusing the whole folder over them
    /// would hide the files that did read for the sake of ones that cannot be
    /// shown either way. Their number is bounded by the per-object read giving
    /// up after a few consecutive failures, so this case cannot quietly grow
    /// into most of a folder — that is what `abandoned` is, and an abandoned
    /// fragment is not an enumeration.
    var isEnumerable: Bool {
        switch self {
        case .complete, .undescribedObjects: true
        case .abandoned: false
        }
    }
}

/// One coherent directory generation and the handles that backed it.
struct MTPDirectoryListing: Sendable {
    let items: [MTPItem]
    let handlesByName: [String: UInt32]
    let readAt: Date
    let coverage: MTPListingCoverage

    init(
        items: [MTPItem],
        handlesByName: [String: UInt32],
        readAt: Date = Date(),
        coverage: MTPListingCoverage = .complete
    ) {
        self.items = items
        self.handlesByName = handlesByName
        self.readAt = readAt
        self.coverage = coverage
    }

    var age: TimeInterval { Date().timeIntervalSince(readAt) }
    var isComplete: Bool { coverage.isComplete }
}

/// Stores directory snapshots and shares an in-flight device read among all
/// callers asking for the same folder.
final class MTPFolderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var listingsByFolder: [MTPItemID: MTPDirectoryListing] = [:]
    private var readsInFlight: [MTPItemID: Task<MTPDirectoryListing, Error>] = [:]
    private var verifiedHandles: [MTPItemID: VerifiedHandle] = [:]

    private struct VerifiedHandle {
        let handle: UInt32
        let size: UInt64?
        let verifiedAt: ContinuousClock.Instant
    }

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
        lock.withLock {
            listingsByFolder.removeAll()
            verifiedHandles.removeAll()
        }
    }

    // MARK: - Recently verified handles

    /// A handle the device confirmed for this item within the trust window.
    ///
    /// Android can reassign a handle to a different object mid-connection, so
    /// the trust is short, is never extended by use, and holds only while the
    /// current listing still maps the name to the same handle.
    func verifiedHandle(for item: MTPItem, now: ContinuousClock.Instant = .now) -> UInt32? {
        lock.withLock {
            guard let verified = verifiedHandles[item.id],
                  now - verified.verifiedAt < MTPTuning.handleTrustWindow,
                  verified.size == item.size,
                  listedHandle(for: item.id) == verified.handle
            else { return nil }
            return verified.handle
        }
    }

    /// `verifiedAt` is when the check was sent, not when its answer arrived.
    func recordVerified(
        _ handle: UInt32,
        for item: MTPItem,
        at verifiedAt: ContinuousClock.Instant = .now
    ) {
        lock.withLock {
            // Reading a folder of photos touches each file once; without this
            // the table would keep an entry for every one of them.
            verifiedHandles = verifiedHandles.filter {
                verifiedAt - $0.value.verifiedAt < MTPTuning.handleTrustWindow
            }
            verifiedHandles[item.id] = VerifiedHandle(
                handle: handle,
                size: item.size,
                verifiedAt: verifiedAt
            )
        }
    }

    func forgetVerifiedHandle(for id: MTPItemID) {
        _ = lock.withLock { verifiedHandles.removeValue(forKey: id) }
    }

    /// Must be called with the lock held.
    private func listedHandle(for id: MTPItemID) -> UInt32? {
        guard let parent = id.parent, let name = id.name else { return nil }
        return listingsByFolder[parent]?.handlesByName[name]
    }
}
