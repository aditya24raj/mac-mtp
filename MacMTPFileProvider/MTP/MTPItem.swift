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
    /// it displays for itself. What it decides is which items are in the first
    /// chunk, and that is the part someone waits on.
    ///
    /// A chunk is sized in items but paid out in rows. Measured on a Pixel 6a: a
    /// 26-entry storage root sorted by name alone begins `.$Trash$`,
    /// `.mixplorer`, `.recycle`, `.trash-storage`, `Alarms`, so a chunk of five
    /// bought one visible folder and the window then looked stalled until the
    /// rest arrived. Hidden entries cluster at exactly the start of a name sort
    /// and exactly in the storage roots where this matters, so they go last:
    /// the first chunk then buys visible rows for the same replication cost,
    /// and the hidden ones arrive at the end of the fill where nothing is
    /// waiting on them.
    static func precedesInFolderListing(_ lhs: MTPItem, _ rhs: MTPItem) -> Bool {
        if lhs.isHiddenInFinder != rhs.isHiddenInFinder {
            return rhs.isHiddenInFinder
        }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
