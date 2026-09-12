import Foundation

/// The complete backend surface used by the shipping read-only FSKit volume.
///
/// Directory pagination belongs to FSKit: a backend returns one coherent,
/// sufficiently fresh snapshot and the volume applies cookies to that snapshot.
protocol MTPReadOnlyBackend: Sendable {
    func rootItems() async throws -> [MTPItem]
    func directorySnapshot(of itemID: MTPItemID) async throws -> [MTPItem]
    func readContents(
        of id: MTPItemID,
        offset: UInt64,
        length: Int
    ) async throws -> Data

    /// Ends in-flight work. A physical disconnect also permits the device
    /// session to discard its now-invalid libmtp handle.
    func invalidate(deviceDisconnected: Bool)
}

extension MTPReadOnlyBackend {
    func invalidate(deviceDisconnected: Bool) {}
}

enum MTPBackendError: Error, Equatable, Sendable {
    case itemNotFound(MTPItemID)
    case notAContainer(MTPItemID)
    case contentsUnavailable(MTPItemID)
    /// A folder read could not account for the objects the folder reported, so
    /// there is no generation that can be served as its contents.
    case incompleteListing(MTPItemID)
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
            "MTP item \(id.rawValue) has no readable contents."
        case .incompleteListing(let id):
            "The contents of \(id.rawValue) could not be read completely."
        case .deviceUnavailable(let detail):
            "The MTP device is unavailable. \(detail)"
        case .operationFailed(let detail):
            "The MTP operation failed. \(detail)"
        }
    }
}
