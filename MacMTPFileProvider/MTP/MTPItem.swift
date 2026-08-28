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
struct MTPItem: Hashable, Sendable {
    let id: MTPItemID
    private let storageName: String?
    let kind: MTPItemKind
    let size: UInt64?
    let modificationDate: Date?

    var storageID: UInt32 { id.storageID }
    var parentID: MTPItemID? { id.parent }
    /// The force-unwrap is total across the two initializers below, which are
    /// the only ones: an object identifier always has a last component, and the
    /// storage initializer is the only one that leaves `id.name` nil — and the
    /// only one that sets `storageName`.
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
