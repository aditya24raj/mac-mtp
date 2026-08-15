import Foundation

protocol MTPBackend: Sendable {
    /// A nonblocking metadata lookup used by File Provider's synchronous
    /// enumerator factory. A real device backend should serve this from its
    /// local metadata snapshot rather than touching USB on the calling thread.
    func cachedItem(for id: MTPItemID) -> MTPItem?
    func rootItems() async throws -> [MTPItem]
    func workingSetItems() async throws -> [MTPItem]
    func children(of itemID: MTPItemID) async throws -> [MTPItem]
    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage
    func item(for id: MTPItemID) async throws -> MTPItem
    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws
    /// Returns an already-small preview for an item, or `nil` when the device
    /// has none. Never falls back to downloading the full object: the whole
    /// point is to keep a folder of photos off the content-transfer path.
    func thumbnail(for id: MTPItemID) async throws -> Data?
    func invalidate()
}

extension MTPBackend {
    func invalidate() {}

    func thumbnail(for id: MTPItemID) async throws -> Data? { nil }

    func fetchContents(of id: MTPItemID, to destination: URL) async throws {
        try await fetchContents(of: id, to: destination, progress: nil)
    }

    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage {
        let children = try await children(of: itemID)
        let safeOffset = min(max(0, offset), children.count)
        let end = min(children.count, safeOffset + max(1, limit))
        return MTPItemPage(
            items: Array(children[safeOffset..<end]),
            nextOffset: end < children.count ? end : nil
        )
    }
}

struct MTPItemPage: Equatable, Sendable {
    let items: [MTPItem]
    let nextOffset: Int?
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
        }
    }
}
