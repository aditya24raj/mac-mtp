import Foundation

protocol MTPBackend: Sendable {
    /// A nonblocking metadata lookup used by File Provider's synchronous
    /// enumerator factory. A real device backend should serve this from its
    /// local metadata snapshot rather than touching USB on the calling thread.
    func cachedItem(for id: MTPItemID) -> MTPItem?
    func rootItems() async throws -> [MTPItem]
    func children(of itemID: MTPItemID) async throws -> [MTPItem]
    func item(for id: MTPItemID) async throws -> MTPItem
    func fetchContents(of id: MTPItemID, to destination: URL) async throws
}

enum MTPBackendError: Error, Equatable, Sendable {
    case itemNotFound(MTPItemID)
    case notAContainer(MTPItemID)
    case contentsUnavailable(MTPItemID)
    case contentGenerationFailed(MTPItemID)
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
        }
    }
}
