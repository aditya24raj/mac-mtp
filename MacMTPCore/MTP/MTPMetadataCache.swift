import Foundation

/// Bounded in-memory metadata learned while browsing a device.
///
/// Listings already keep the current folder's children in `MTPFolderCache`,
/// while this table serves item lookups by identifier (such as `readContents`)
/// and bounds memory on large phones while always retaining storage roots.
///
/// Disk persistence was removed after live Pixel 6a measurements showed no
/// browsing speedup and a cold-start decode penalty on large phones; see
/// `Docs/CleanupValidation.md`.
final class MTPMetadataCache: @unchecked Sendable {
    private let maximumItems: Int
    private let itemsAfterEviction: Int

    private let lock = NSLock()
    private let rootIDs: Set<MTPItemID>
    private let orderedRootIDs: [MTPItemID]
    private var itemsByID: [MTPItemID: MTPItem]
    private var useOrderByID: [MTPItemID: Int] = [:]
    private var useCounter = 0

    init(
        rootItems: [MTPItem],
        maximumItems: Int = MTPTuning.metadataCacheItems
    ) {
        self.maximumItems = max(rootItems.count + 1, maximumItems)
        itemsAfterEviction = max(rootItems.count, self.maximumItems * 9 / 10)
        orderedRootIDs = rootItems.map(\.id)
        rootIDs = Set(orderedRootIDs)
        itemsByID = Dictionary(rootItems.map { ($0.id, $0) }) { _, latest in latest }
        for id in itemsByID.keys {
            useCounter += 1
            useOrderByID[id] = useCounter
        }
    }

    func item(for id: MTPItemID) -> MTPItem? {
        lock.withLock {
            guard let item = itemsByID[id] else { return nil }
            useCounter += 1
            useOrderByID[id] = useCounter
            return item
        }
    }

    func rootItems() -> [MTPItem] {
        lock.withLock { orderedRootIDs.compactMap { itemsByID[$0] } }
    }

    func allItems() -> [MTPItem] {
        lock.withLock {
            itemsByID.values.sorted {
                if $0.kind == .storage, $1.kind != .storage { return true }
                if $0.kind != .storage, $1.kind == .storage { return false }
                return $0.id.rawValue < $1.id.rawValue
            }
        }
    }

    func merge(_ items: [MTPItem]) {
        lock.withLock {
            for item in items {
                itemsByID[item.id] = item
                useCounter += 1
                useOrderByID[item.id] = useCounter
            }
            evictIfNeededLocked()
        }
    }

    private func evictIfNeededLocked() {
        guard itemsByID.count > maximumItems else { return }

        // Storage roots anchor every lookup path and must survive eviction.
        let evictable = useOrderByID
            .filter { !rootIDs.contains($0.key) }
            .sorted { $0.value < $1.value }
        let excess = itemsByID.count - itemsAfterEviction
        for (id, _) in evictable.prefix(excess) {
            itemsByID.removeValue(forKey: id)
            useOrderByID.removeValue(forKey: id)
        }
    }
}

