import Foundation
import OSLog

/// Durable metadata learned while browsing a device.
///
/// `enumerator(for:request:)` must resolve a container identifier synchronously,
/// so this snapshot is what keeps a folder browsable after macOS relaunches the
/// extension. It is bounded because a large phone would otherwise grow the file
/// without limit, and the whole file is decoded during extension initialization.
final class MTPMetadataCache: @unchecked Sendable {
    /// The persisted shape of an item: only what its identifier cannot supply.
    ///
    /// `storageID`, `parentID` and `name` are all recoverable from `id`, and
    /// the parent was a second full path string on every record, so storing
    /// them again roughly doubled both the file and the decode that blocks a
    /// cold open. Measured on a 9,034-item Pixel 6a snapshot: 1,929 KB against
    /// 891 KB, and the decode-and-index that runs in the extension's
    /// initializer fell by about a quarter.
    ///
    /// The keys are single letters because they repeat once per item.
    private struct StoredItem: Codable {
        let i: MTPItemID
        let k: MTPItemKind
        let s: UInt64?
        let m: Date?
        /// Only a storage root has a name its identifier cannot supply.
        let n: String?

        init(_ item: MTPItem) {
            i = item.id
            k = item.kind
            s = item.size
            m = item.modificationDate
            n = item.id.name == nil ? item.name : nil
        }

        var item: MTPItem {
            MTPItem(
                id: i,
                storageID: i.storageID,
                parentID: i.parent,
                name: i.name ?? n ?? "",
                kind: k,
                size: s,
                modificationDate: m
            )
        }
    }

    private let maximumItems: Int
    private let itemsAfterEviction: Int

    private let lock = NSLock()
    private let persistenceQueue = DispatchQueue(
        label: "dev.mac-mtp.metadata-persistence",
        qos: .utility
    )
    private let rootIDs: Set<MTPItemID>
    private let orderedRootIDs: [MTPItemID]
    private let snapshotURL: URL
    private var itemsByID: [MTPItemID: MTPItem]
    private var useOrderByID: [MTPItemID: Int] = [:]
    private var useCounter = 0
    private var persistenceGeneration = 0

    init(
        rootItems: [MTPItem],
        snapshotURL: URL,
        maximumItems: Int = 20_000,
        snapshotLifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
        now: Date = Date()
    ) {
        self.snapshotURL = snapshotURL
        self.maximumItems = max(rootItems.count + 1, maximumItems)
        itemsAfterEviction = max(rootItems.count, self.maximumItems * 9 / 10)
        orderedRootIDs = rootItems.map(\.id)
        rootIDs = Set(orderedRootIDs)

        let logger = Logger(subsystem: "dev.macmtp.prototype", category: "extension")

        // An expired snapshot is deleted rather than merely ignored. What it
        // holds is an index of the phone's file tree, so leaving a file this
        // build has already decided not to trust sitting in the container would
        // keep the data without any of the benefit.
        let storedItems: [MTPItem]
        if FileManager.default.fileExists(atPath: snapshotURL.path),
           MTPDeviceRegistry.isExpired(snapshotURL, olderThan: snapshotLifetime, now: now) {
            try? FileManager.default.removeItem(at: snapshotURL)
            logger.info("Discarded a metadata snapshot older than its lifetime")
            storedItems = []
        } else {
            // Timed because this runs inside the extension's initializer, which
            // is on the path to a folder's first paint: macOS builds the
            // extension when Finder first touches the domain, and nothing can be
            // answered until this returns. The bound above is 20,000 items, so
            // this is the largest fixed cost in a cold open and it had never
            // been measured.
            let decodeStart = DispatchTime.now()
            storedItems = (try? JSONDecoder().decode(
                [StoredItem].self,
                from: Data(contentsOf: snapshotURL)
            ))?.map(\.item) ?? []
            logger.info(
                "Decoded \(storedItems.count, privacy: .public) snapshot items in \((DispatchTime.now().uptimeNanoseconds &- decodeStart.uptimeNanoseconds) / 1_000_000, privacy: .public) ms"
            )
        }
        itemsByID = Dictionary(storedItems.map { ($0.id, $0) }) { _, latest in latest }
        for item in rootItems {
            itemsByID[item.id] = item
        }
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
        let generation = lock.withLock {
            for item in items {
                itemsByID[item.id] = item
                useCounter += 1
                useOrderByID[item.id] = useCounter
            }
            evictIfNeededLocked()
            persistenceGeneration += 1
            return persistenceGeneration
        }

        // A large folder can produce hundreds of File Provider pages. Rewriting
        // the complete JSON snapshot after every page creates quadratic I/O and
        // blocks the interactive enumeration path. Persist the latest generation
        // after page activity has settled instead.
        persistenceQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.persist(generation: generation)
        }
    }

    /// Writes the snapshot without waiting out the debounce. Finishing a folder
    /// is the point where losing this metadata would cost a later
    /// `enumerator(for:)` its synchronous container lookup.
    func flush() {
        let generation = lock.withLock { persistenceGeneration }
        persistenceQueue.async { [weak self] in
            self?.persist(generation: generation)
        }
    }

    /// Blocks until every scheduled write has run. Tests only.
    func waitForPendingWrites() {
        persistenceQueue.sync {}
    }

    /// Forgets an item and everything below it, then rewrites the snapshot.
    ///
    /// Written through immediately rather than debounced: this is called after
    /// a delete or a move, and a snapshot that still describes the old shape is
    /// what a restarted extension would answer `enumerator(for:)` from.
    func removeSubtree(at id: MTPItemID) {
        lock.withLock {
            // The keys are collected before anything is removed: this walks the
            // whole snapshot, and mutating the dictionary under its own key
            // sequence is not defined.
            let affected = itemsByID.keys.filter { $0 == id || $0.isDescendant(of: id) }
            for key in affected where !rootIDs.contains(key) {
                itemsByID.removeValue(forKey: key)
                useOrderByID.removeValue(forKey: key)
            }
            persistenceGeneration += 1
        }
        flush()
    }

    /// Moves an item and its descendants to a new path, keeping the metadata
    /// already learned about them.
    func moveSubtree(from oldID: MTPItemID, to newID: MTPItemID) {
        lock.withLock {
            let affected = itemsByID.keys.filter { $0 == oldID || $0.isDescendant(of: oldID) }
            for key in affected {
                guard let item = itemsByID.removeValue(forKey: key) else { continue }
                useOrderByID.removeValue(forKey: key)
                let movedID = key == oldID ? newID : (key.reparented(from: oldID, to: newID) ?? key)
                let movedParent = key == oldID ? newID.parent : item.parentID.flatMap {
                    $0 == oldID ? newID : $0.reparented(from: oldID, to: newID)
                }
                itemsByID[movedID] = MTPItem(
                    id: movedID,
                    storageID: movedID.storageID,
                    parentID: movedParent,
                    name: movedID.name ?? item.name,
                    kind: item.kind,
                    size: item.size,
                    modificationDate: item.modificationDate
                )
                useCounter += 1
                useOrderByID[movedID] = useCounter
            }
            persistenceGeneration += 1
        }
        flush()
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

    private func persist(generation: Int) {
        let snapshot: [MTPItem]? = lock.withLock {
            guard generation == persistenceGeneration else { return nil }
            return Array(itemsByID.values)
        }
        guard let snapshot else { return }

        do {
            try FileManager.default.createDirectory(
                at: snapshotURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot.map(StoredItem.init))
                .write(to: snapshotURL, options: .atomic)
        } catch {
            // Persistence improves restart behavior but must never turn a
            // successful USB enumeration into a Finder-visible failure.
        }
    }
}
