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
    private let storageName: String?
    let kind: MTPItemKind
    let size: UInt64?
    let modificationDate: Date?

    var storageID: UInt32 { id.storageID }
    var parentID: MTPItemID? { id.parent }
    var name: String { id.name ?? storageName! }

    init(
        id: MTPItemID,
        kind: MTPItemKind,
        size: UInt64?,
        modificationDate: Date? = nil
    ) {
        precondition(id.kind == .object, "Object items require a path-based identifier.")
        precondition(kind != .storage, "A storage item requires a storage-root identifier.")
        self.id = id
        storageName = nil
        self.kind = kind
        self.size = size
        self.modificationDate = modificationDate
    }

    init(storageID: UInt32, name: String) {
        id = MTPItemID(storageID: storageID)
        storageName = name
        kind = .storage
        size = nil
        modificationDate = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case kind
        case size
        case modificationDate
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let id = try values.decode(MTPItemID.self, forKey: .id)
        let kind = try values.decode(MTPItemKind.self, forKey: .kind)
        let encodedName = try values.decodeIfPresent(String.self, forKey: .name)

        switch id.kind {
        case .storage:
            guard kind == .storage, let encodedName else {
                throw DecodingError.dataCorruptedError(
                    forKey: .id,
                    in: values,
                    debugDescription: "A storage item requires a name and storage kind."
                )
            }
            storageName = encodedName
        case .object:
            guard kind != .storage, encodedName == nil || encodedName == id.name else {
                throw DecodingError.dataCorruptedError(
                    forKey: .id,
                    in: values,
                    debugDescription: "Object identity metadata disagrees with its identifier."
                )
            }
            storageName = nil
        }

        self.id = id
        self.kind = kind
        size = try values.decodeIfPresent(UInt64.self, forKey: .size)
        modificationDate = try values.decodeIfPresent(Date.self, forKey: .modificationDate)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encodeIfPresent(storageName, forKey: .name)
        try values.encode(kind, forKey: .kind)
        try values.encodeIfPresent(size, forKey: .size)
        try values.encodeIfPresent(modificationDate, forKey: .modificationDate)
    }
}

extension MTPItem {
    /// Whether Finder will draw a row for this item.
    ///
    /// A dot-prefixed name is hidden by Finder, and File Provider exposes no
    /// separate hidden flag for a provider to set, so the name is the whole
    /// test.
    var isHiddenInFinder: Bool {
        name.hasPrefix(".")
    }

    /// The order a folder's children are handed to File Provider in.
    ///
    /// This decides nothing about how a folder looks, because Finder sorts what
    /// it displays for itself. What it decides is which items land in the first
    /// chunk, and that is the part someone waits on — so hidden entries, which
    /// cluster at the start of a name sort, go last.
    /// See Docs/Measurements.md#hidden-entries-sort-last.
    static func precedesInFolderListing(_ lhs: MTPItem, _ rhs: MTPItem) -> Bool {
        if lhs.isHiddenInFinder != rhs.isHiddenInFinder {
            return rhs.isHiddenInFinder
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
