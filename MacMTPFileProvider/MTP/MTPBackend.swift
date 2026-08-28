import Foundation

protocol MTPBackend: Sendable {
    /// A nonblocking metadata lookup used by File Provider's synchronous
    /// enumerator factory. A real device backend should serve this from its
    /// local metadata snapshot rather than touching USB on the calling thread.
    func cachedItem(for id: MTPItemID) -> MTPItem?
    func rootItems() async throws -> [MTPItem]
    func workingSetItems() async throws -> [MTPItem]
    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage
    func item(for id: MTPItemID) async throws -> MTPItem
    /// Re-reads a folder that was served from a stale listing and reports what
    /// changed. Nobody is waiting on this, so a backend that touches hardware
    /// should run it behind whatever an interactive request would use.
    func refreshListing(of itemID: MTPItemID) async throws -> MTPListingChanges
    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws
    /// Returns an already-small preview for an item, or `nil` when the device
    /// has none. Never falls back to downloading the full object: the whole
    /// point is to keep a folder of photos off the content-transfer path.
    func thumbnail(for id: MTPItemID) async throws -> Data?

    // MARK: - Mutation

    /// Creates an empty folder and returns it as the device now describes it.
    func createFolder(named name: String, in parent: MTPItemID) async throws -> MTPItem

    /// Sends a local file into a container as a new object.
    ///
    /// `name` is passed separately from `source` because the file handed over
    /// by File Provider lives under a temporary name of the system's choosing.
    func createFile(
        named name: String,
        in parent: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem

    /// Removes an object.
    ///
    /// `recursive` is File Provider's word, and it decides what happens to a
    /// container that is not empty: with it, everything below goes too;
    /// without it, the deletion has to be refused rather than quietly widened.
    func deleteItem(_ id: MTPItemID, recursive: Bool) async throws

    /// Renames an object, moves it, or both, and returns it at its new
    /// location. Renaming and moving are one operation here because identity is
    /// the path: both change the identifier, and doing them in two steps would
    /// publish an identifier for a location the item only briefly occupied.
    func moveItem(
        _ id: MTPItemID,
        toParent parent: MTPItemID,
        named name: String
    ) async throws -> MTPItem

    /// Replaces an object's bytes, keeping its name and parent — and therefore
    /// its identifier.
    func replaceContents(
        of id: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem

    func invalidate()

    /// Asks to be told when the device changes something itself, naming the
    /// folders whose listings no longer describe it.
    ///
    /// Nothing else in this protocol is a subscription, and this is one because
    /// the report has no request to answer: a photo taken on the phone belongs
    /// to no Finder operation. A backend that cannot hear from its device
    /// inherits a no-op, which is honest — it never calls back rather than
    /// calling back with nothing.
    func observeChanges(_ handler: @escaping @Sendable (Set<MTPItemID>) -> Void)
}

extension MTPBackend {
    func invalidate() {}

    func observeChanges(_ handler: @escaping @Sendable (Set<MTPItemID>) -> Void) {}

    /// A backend that never serves a stale page is never asked to refresh one.
    func refreshListing(of itemID: MTPItemID) async throws -> MTPListingChanges {
        .none
    }

    // Read-only backends inherit these. `writeUnsupported` is deliberately
    // distinct from a failed write: the extension turns it into a "the provider
    // does not do this" answer that stops macOS from retrying, where a failure
    // is retried.
    func createFolder(named name: String, in parent: MTPItemID) async throws -> MTPItem {
        throw MTPBackendError.writeUnsupported("creating folders")
    }

    func createFile(
        named name: String,
        in parent: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        throw MTPBackendError.writeUnsupported("uploading files")
    }

    func deleteItem(_ id: MTPItemID, recursive: Bool) async throws {
        throw MTPBackendError.writeUnsupported("deleting items")
    }

    func deleteItem(_ id: MTPItemID) async throws {
        try await deleteItem(id, recursive: true)
    }

    func moveItem(
        _ id: MTPItemID,
        toParent parent: MTPItemID,
        named name: String
    ) async throws -> MTPItem {
        throw MTPBackendError.writeUnsupported("renaming and moving items")
    }

    func replaceContents(
        of id: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        throw MTPBackendError.writeUnsupported("changing file contents")
    }

    func thumbnail(for id: MTPItemID) async throws -> Data? { nil }

    func fetchContents(of id: MTPItemID, to destination: URL) async throws {
        try await fetchContents(of: id, to: destination, progress: nil)
    }

    /// Every child of a container, however many pages that takes.
    ///
    /// Nothing in the extension calls this — File Provider always pages, which
    /// is why paging is the requirement — but it is the natural way to ask in a
    /// test, and deriving it here keeps backends from each implementing both.
    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        var items: [MTPItem] = []
        var offset = 0
        while true {
            let page = try await childrenPage(of: itemID, offset: offset, limit: 1_000)
            items += page.items
            guard let nextOffset = page.nextOffset else { return items }
            offset = nextOffset
        }
    }
}

struct MTPItemPage: Equatable, Sendable {
    let items: [MTPItem]
    let nextOffset: Int?
    /// Set when these items came from a folder read old enough that the backend
    /// wants it re-read. The page is served anyway — waiting on the device is
    /// the cost this avoids — and the caller owes the re-read back through the
    /// change feed. Only ever set on the page that starts an enumeration.
    let isStale: Bool

    init(items: [MTPItem], nextOffset: Int?, isStale: Bool = false) {
        self.items = items
        self.nextOffset = nextOffset
        self.isStale = isStale
    }

    /// One page of a list that is already in memory.
    ///
    /// The bounds are clamped rather than trusted: an offset comes back from
    /// the system across a batch boundary, and the listing behind it may have
    /// been replaced by a re-read in between.
    init(slicing items: [MTPItem], offset: Int, limit: Int, isStale: Bool = false) {
        let start = min(max(0, offset), items.count)
        let end = min(items.count, start + max(1, limit))
        self.init(
            items: Array(items[start..<end]),
            nextOffset: end < items.count ? end : nil,
            isStale: isStale
        )
    }
}

/// What re-reading a folder turned up against the listing Finder was shown.
struct MTPListingChanges: Equatable, Sendable {
    /// Items that are new, or whose metadata moved.
    let changed: [MTPItem]
    /// Items the folder no longer holds.
    ///
    /// Only ever populated from a re-read that accounted for the whole folder.
    /// A listing that gave up partway would otherwise report its own missing
    /// tail as deleted, and a file vanishing from Finder that still exists on
    /// the phone is a worse failure than one that lingers.
    let removed: [MTPItemID]

    static let none = MTPListingChanges(changed: [], removed: [])

    var isEmpty: Bool { changed.isEmpty && removed.isEmpty }
}

/// Carries byte counts out of an in-flight transfer and a cancellation flag back
/// into it. A libmtp download runs inside one blocking C call, so cancellation
/// can only be observed from that call's progress callback; `isCancelled` is
/// polled there rather than checked between Swift suspension points.
final class MTPTransferProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let onUpdate: (@Sendable (_ sent: UInt64, _ total: UInt64) -> Void)?
    private var cancelled = false

    init(onUpdate: (@Sendable (_ sent: UInt64, _ total: UInt64) -> Void)? = nil) {
        self.onUpdate = onUpdate
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock { cancelled = true }
    }

    func report(sent: UInt64, total: UInt64) {
        onUpdate?(sent, total)
    }
}

enum MTPBackendError: Error, Equatable, Sendable {
    case itemNotFound(MTPItemID)
    case notAContainer(MTPItemID)
    case contentsUnavailable(MTPItemID)
    case contentGenerationFailed(MTPItemID)
    case deviceUnavailable(String)
    case operationFailed(String)
    /// A name is already taken in the destination container. MTP itself permits
    /// two objects with one name in one folder; this provider cannot, because
    /// the path is the identity.
    case nameInUse(MTPItemID)
    /// A container was asked to go without its contents being included.
    case containerNotEmpty(MTPItemID)
    case writeUnsupported(String)
}

extension MTPBackendError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .itemNotFound(let id):
            "No MTP item exists for \(id.rawValue)."
        case .notAContainer(let id):
            "MTP item \(id.rawValue) cannot contain children."
        case .contentsUnavailable(let id):
            "MTP item \(id.rawValue) has no downloadable contents."
        case .contentGenerationFailed(let id):
            "Could not generate fake contents for MTP item \(id.rawValue)."
        case .deviceUnavailable(let detail):
            "The MTP device is unavailable. \(detail)"
        case .operationFailed(let detail):
            "The MTP operation failed. \(detail)"
        case .nameInUse(let id):
            "Something named \(id.name ?? id.rawValue) is already there."
        case .containerNotEmpty(let id):
            "\(id.name ?? id.rawValue) still has items in it."
        case .writeUnsupported(let operation):
            "This device connection does not support \(operation)."
        }
    }
}

struct UnavailableMTPBackend: MTPBackend, Sendable {
    let detail: String

    func cachedItem(for id: MTPItemID) -> MTPItem? { nil }
    func rootItems() async throws -> [MTPItem] { throw error }
    func workingSetItems() async throws -> [MTPItem] { throw error }
    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage { throw error }
    func item(for id: MTPItemID) async throws -> MTPItem { throw error }
    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws { throw error }

    // Explicitly a device problem rather than the protocol's default "this
    // provider does not do writes". The distinction reaches the user: an
    // unavailable device is worth retrying once the phone is unlocked, and
    // macOS only retries the transient one.
    func createFolder(named name: String, in parent: MTPItemID) async throws -> MTPItem {
        throw error
    }

    func createFile(
        named name: String,
        in parent: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem { throw error }

    func deleteItem(_ id: MTPItemID, recursive: Bool) async throws { throw error }

    func moveItem(
        _ id: MTPItemID,
        toParent parent: MTPItemID,
        named name: String
    ) async throws -> MTPItem { throw error }

    func replaceContents(
        of id: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem { throw error }

    private var error: MTPBackendError { .deviceUnavailable(detail) }
}

/// Serves an empty hierarchy. The placeholder domain is never browsed by a
/// person, but macOS still enumerates it, and an empty root settles that in one
/// exchange where an error would be retried.
struct EmptyMTPBackend: MTPBackend, Sendable {
    func cachedItem(for id: MTPItemID) -> MTPItem? { nil }
    func rootItems() async throws -> [MTPItem] { [] }
    func workingSetItems() async throws -> [MTPItem] { [] }
    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage { MTPItemPage(items: [], nextOffset: nil) }
    func item(for id: MTPItemID) async throws -> MTPItem { throw MTPBackendError.itemNotFound(id) }
    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws { throw MTPBackendError.contentsUnavailable(id) }
}
