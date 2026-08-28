import Foundation

/// A deterministic MTP-shaped device used by the File Provider proof of concept.
///
/// The fixture tree starts identical on every launch but is no longer immutable:
/// the write path has to be exercisable without a phone plugged in, and a
/// backend that refuses every mutation can only prove that the extension's
/// error handling works. Mutations live in `FakeMTPStore`, so a copy of this
/// struct still sees what another copy wrote — which is also how a real device
/// behaves.
struct FakeMTPBackend: MTPBackend, Sendable {
    enum FixtureIDs {
        static let internalStorage = MTPItemID(storageID: 0x0001_0001)
        static let dcim = internalStorage.appending("DCIM")
        static let camera = dcim.appending("Camera")
        static let download = internalStorage.appending("Download")
        static let image1 = camera.appending("IMG_0001.jpg")
        static let image2 = camera.appending("IMG_0002.jpg")
        static let hello = download.appending("hello.txt")
    }

    static let helloText = "Hello from mac-mtp.\n"

    private static let jpegFixture = Data(base64Encoded: """
        /9j/4AAQSkZJRgABAQAASABIAAD/4QBARXhpZgAATU0AKgAAAAgAAYdpAAQAAAABAAAAGgAAAAAAAqACAAQAAAABAAAAAqADAAQAAAABAAAAAgAAAAD/wAARCAACAAIDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9sAQwACAgICAgIDAgIDBQMDAwUGBQUFBQYIBgYGBgYICggICAgICAoKCgoKCgoKDAwMDAwMDg4ODg4PDw8PDw8PDw8P/9sAQwECAgIEBAQHBAQHEAsJCxAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ/90ABAAB/9oADAMBAAIRAxEAPwDh6KKK/sw/ks//2Q==
        """, options: .ignoreUnknownCharacters)!

    private static let storageID: UInt32 = 0x0001_0001

    private let store: FakeMTPStore

    init() {
        let helloData = Data(Self.helloText.utf8)

        let items = [
            MTPItem(
                storageID: Self.storageID,
                name: "Internal Storage"
            ),
            MTPItem(
                id: FixtureIDs.dcim,
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.camera,
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.download,
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.image1,
                kind: .file,
                size: UInt64(Self.jpegFixture.count)
            ),
            MTPItem(
                id: FixtureIDs.image2,
                kind: .file,
                size: UInt64(Self.jpegFixture.count)
            ),
            MTPItem(
                id: FixtureIDs.hello,
                kind: .file,
                size: UInt64(helloData.count)
            ),
        ]

        let children: [MTPItemID: [MTPItemID]] = [
            FixtureIDs.internalStorage: [FixtureIDs.dcim, FixtureIDs.download],
            FixtureIDs.dcim: [FixtureIDs.camera],
            FixtureIDs.camera: [FixtureIDs.image1, FixtureIDs.image2],
            FixtureIDs.download: [FixtureIDs.hello],
        ]
        store = FakeMTPStore(
            items: items,
            rootItemIDs: [FixtureIDs.internalStorage],
            childIDsByParent: children,
            contentsByID: [
                FixtureIDs.image1: Self.jpegFixture,
                FixtureIDs.image2: Self.jpegFixture,
                FixtureIDs.hello: helloData,
            ]
        )
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? {
        store.item(for: id)
    }

    func rootItems() async throws -> [MTPItem] {
        store.rootItems()
    }

    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage {
        let container = try itemValue(for: itemID)
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(itemID)
        }
        return MTPItemPage(slicing: store.children(of: itemID), offset: offset, limit: limit)
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        try itemValue(for: id)
    }

    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws {
        let requestedItem = try itemValue(for: id)
        guard requestedItem.kind == .file, let data = store.contents(of: id) else {
            throw MTPBackendError.contentsUnavailable(id)
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
        progress?.report(sent: UInt64(data.count), total: UInt64(data.count))
    }

    func thumbnail(for id: MTPItemID) async throws -> Data? {
        let requestedItem = try itemValue(for: id)
        guard requestedItem.kind == .file,
              let data = store.contents(of: id),
              data.starts(with: [0xff, 0xd8])
        else {
            // Matches a real device: only image objects carry a preview.
            return nil
        }
        return data
    }

    // MARK: - Mutation

    func createFolder(named name: String, in parent: MTPItemID) async throws -> MTPItem {
        let id = try validatedDestination(named: name, in: parent)
        let folder = MTPItem(
            id: id,
            kind: .folder,
            size: nil,
            modificationDate: Date()
        )
        store.insert(folder, in: parent, contents: nil)
        return folder
    }

    func createFile(
        named name: String,
        in parent: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        let id = try validatedDestination(named: name, in: parent)
        let data = try Data(contentsOf: source)
        try Self.reportSendingAllOf(data, to: progress)
        let file = MTPItem(
            id: id,
            kind: .file,
            size: UInt64(data.count),
            modificationDate: Date()
        )
        store.insert(file, in: parent, contents: data)
        return file
    }

    func deleteItem(_ id: MTPItemID, recursive: Bool) async throws {
        let item = try itemValue(for: id)
        guard item.kind != .storage else {
            throw MTPBackendError.writeUnsupported("deleting a storage")
        }
        if !recursive, item.kind.isContainer, !store.children(of: id).isEmpty {
            throw MTPBackendError.containerNotEmpty(id)
        }
        store.removeSubtree(at: id)
    }

    func moveItem(
        _ id: MTPItemID,
        toParent parent: MTPItemID,
        named name: String
    ) async throws -> MTPItem {
        let item = try itemValue(for: id)
        guard item.kind != .storage else {
            throw MTPBackendError.writeUnsupported("moving a storage")
        }
        let destination = parent.appending(name)
        guard destination != id else { return item }
        guard !destination.isDescendant(of: id) else {
            throw MTPBackendError.operationFailed("A folder cannot be moved inside itself.")
        }
        _ = try validatedDestination(named: name, in: parent)
        store.moveSubtree(from: id, to: destination)
        return try itemValue(for: destination)
    }

    func replaceContents(
        of id: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        let item = try itemValue(for: id)
        guard item.kind == .file else {
            throw MTPBackendError.contentsUnavailable(id)
        }
        let data = try Data(contentsOf: source)
        try Self.reportSendingAllOf(data, to: progress)
        store.replaceContents(of: id, with: data)
        return try itemValue(for: id)
    }

    /// Rejects a destination that is not a writable container, or whose name is
    /// already taken. MTP would allow the duplicate; this provider cannot,
    /// because two objects would then share one identifier.
    private func validatedDestination(named name: String, in parent: MTPItemID) throws -> MTPItemID {
        let container = try itemValue(for: parent)
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(parent)
        }
        let id = parent.appending(name)
        guard store.item(for: id) == nil else {
            throw MTPBackendError.nameInUse(id)
        }
        return id
    }

    /// Reports the bytes in one step and honours a cancellation asked for
    /// before it. There is no device here to be slow, so there is nothing
    /// meaningful to report partway through.
    private static func reportSendingAllOf(
        _ data: Data,
        to progress: MTPTransferProgress?
    ) throws {
        guard let progress else { return }
        if progress.isCancelled { throw CancellationError() }
        progress.report(sent: UInt64(data.count), total: UInt64(data.count))
    }

    private func itemValue(for id: MTPItemID) throws -> MTPItem {
        guard let item = store.item(for: id) else {
            throw MTPBackendError.itemNotFound(id)
        }
        return item
    }

}

/// The fixture tree's mutable state, shared by every copy of the struct that
/// wraps it.
private final class FakeMTPStore: @unchecked Sendable {
    private let lock = NSLock()
    private let rootItemIDs: [MTPItemID]
    private var itemsByID: [MTPItemID: MTPItem]
    private var childIDsByParent: [MTPItemID: [MTPItemID]]
    private var contentsByID: [MTPItemID: Data]

    init(
        items: [MTPItem],
        rootItemIDs: [MTPItemID],
        childIDsByParent: [MTPItemID: [MTPItemID]],
        contentsByID: [MTPItemID: Data]
    ) {
        itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        self.rootItemIDs = rootItemIDs
        self.childIDsByParent = childIDsByParent
        self.contentsByID = contentsByID
    }

    func item(for id: MTPItemID) -> MTPItem? {
        lock.withLock { itemsByID[id] }
    }

    func rootItems() -> [MTPItem] {
        lock.withLock { rootItemIDs.compactMap { itemsByID[$0] } }
    }

    func children(of parent: MTPItemID) -> [MTPItem] {
        lock.withLock { (childIDsByParent[parent] ?? []).compactMap { itemsByID[$0] } }
    }

    func contents(of id: MTPItemID) -> Data? {
        lock.withLock { contentsByID[id] }
    }

    func insert(_ item: MTPItem, in parent: MTPItemID, contents: Data?) {
        lock.withLock {
            itemsByID[item.id] = item
            childIDsByParent[parent, default: []].append(item.id)
            contentsByID[item.id] = contents
        }
    }

    func replaceContents(of id: MTPItemID, with contents: Data) {
        lock.withLock {
            contentsByID[id] = contents
            guard let existing = itemsByID[id] else { return }
            itemsByID[id] = MTPItem(
                id: existing.id,
                kind: existing.kind,
                size: UInt64(contents.count),
                modificationDate: Date()
            )
        }
    }

    func removeSubtree(at id: MTPItemID) {
        lock.withLock {
            for key in descendantsLocked(of: id) {
                itemsByID.removeValue(forKey: key)
                contentsByID.removeValue(forKey: key)
                childIDsByParent.removeValue(forKey: key)
            }
            if let parent = itemsByID[id]?.parentID ?? id.parent {
                childIDsByParent[parent]?.removeAll { $0 == id }
            }
            itemsByID.removeValue(forKey: id)
            contentsByID.removeValue(forKey: id)
            childIDsByParent.removeValue(forKey: id)
        }
    }

    func moveSubtree(from oldID: MTPItemID, to newID: MTPItemID) {
        lock.withLock {
            let moved = [oldID] + descendantsLocked(of: oldID)
            for key in moved {
                guard let item = itemsByID.removeValue(forKey: key) else { continue }
                let movedID = key == oldID ? newID : (key.reparented(from: oldID, to: newID) ?? key)
                itemsByID[movedID] = MTPItem(
                    id: movedID,
                    kind: item.kind,
                    size: item.size,
                    modificationDate: item.modificationDate
                )
                if let contents = contentsByID.removeValue(forKey: key) {
                    contentsByID[movedID] = contents
                }
                if let children = childIDsByParent.removeValue(forKey: key) {
                    childIDsByParent[movedID] = children.map {
                        $0.reparented(from: oldID, to: newID) ?? $0
                    }
                }
            }
            if let oldParent = oldID.parent {
                childIDsByParent[oldParent]?.removeAll { $0 == oldID }
            }
            if let newParent = newID.parent {
                childIDsByParent[newParent, default: []].append(newID)
            }
        }
    }

    private func descendantsLocked(of id: MTPItemID) -> [MTPItemID] {
        itemsByID.keys.filter { $0.isDescendant(of: id) }
    }
}
