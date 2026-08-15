import Foundation

enum MTPItemKind: String, Codable, Hashable, Sendable {
    case storage
    case folder
    case file

    var isContainer: Bool {
        self != .file
    }
}

/// Backend-owned metadata shaped like an MTP object rather than a filesystem path.
struct MTPItem: Codable, Hashable, Sendable {
    let id: MTPItemID
    let storageID: UInt32
    let parentID: MTPItemID?
    let name: String
    let kind: MTPItemKind
    let size: UInt64?
    let modificationDate: Date?

    init(
        id: MTPItemID,
        storageID: UInt32,
        parentID: MTPItemID?,
        name: String,
        kind: MTPItemKind,
        size: UInt64?,
        modificationDate: Date? = nil
    ) {
        self.id = id
        self.storageID = storageID
        self.parentID = parentID
        self.name = name
        self.kind = kind
        self.size = size
        self.modificationDate = modificationDate
    }

    var objectID: UInt32? {
        id.objectID
    }

    var parentObjectID: UInt32? {
        parentID?.objectID
    }
}
