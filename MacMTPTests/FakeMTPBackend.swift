import CoreGraphics
import Foundation
import ImageIO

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

    static let helloText = helloText(for: Variant.pixel)

    /// Number of synthetic files in a `Large` fixture folder.
    ///
    /// Zero keeps the fixtures small for tests. Raise it to measure what File
    /// Provider costs per item with no device involved: rebuild, relaunch the
    /// app with `--reset-fixtures` for a cold replica, then time listing the
    /// folder.
    static let largeFolderItemCount = 0

    private static let storageID: UInt32 = 0x0001_0001

    private let store: FakeMTPStore

    /// Two fixture personalities, so a test can prove that two backends serve
    /// independent contents the way two phones would.
    enum Variant: String, CaseIterable, Sendable {
        case pixel = "Pixel"
        case samsung = "Samsung Galaxy S24"

        var seed: Int { self == .pixel ? 0 : 2 }
    }

    init(variant: Variant = .pixel) {
        let firstJPEG = Self.makeJPEG(seed: variant.seed + 1)
        let secondJPEG = Self.makeJPEG(seed: variant.seed + 2)
        let helloData = Data(Self.helloText(for: variant).utf8)

        let items = [
            MTPItem(
                id: FixtureIDs.internalStorage,
                storageID: Self.storageID,
                parentID: nil,
                name: "Internal Storage",
                kind: .storage,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.dcim,
                storageID: Self.storageID,
                parentID: FixtureIDs.internalStorage,
                name: "DCIM",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.camera,
                storageID: Self.storageID,
                parentID: FixtureIDs.dcim,
                name: "Camera",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.download,
                storageID: Self.storageID,
                parentID: FixtureIDs.internalStorage,
                name: "Download",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: FixtureIDs.image1,
                storageID: Self.storageID,
                parentID: FixtureIDs.camera,
                name: "IMG_0001.jpg",
                kind: .file,
                size: firstJPEG.map { UInt64($0.count) }
            ),
            MTPItem(
                id: FixtureIDs.image2,
                storageID: Self.storageID,
                parentID: FixtureIDs.camera,
                name: "IMG_0002.jpg",
                kind: .file,
                size: secondJPEG.map { UInt64($0.count) }
            ),
            MTPItem(
                id: FixtureIDs.hello,
                storageID: Self.storageID,
                parentID: FixtureIDs.download,
                name: "hello.txt",
                kind: .file,
                size: UInt64(helloData.count)
            ),
        ]

        let largeFolderID = FixtureIDs.internalStorage.appending("Large")
        var allItems = items
        var largeChildIDs: [MTPItemID] = []
        if Self.largeFolderItemCount > 0 {
            allItems.append(
                MTPItem(
                    id: largeFolderID,
                    storageID: Self.storageID,
                    parentID: FixtureIDs.internalStorage,
                    name: "Large",
                    kind: .folder,
                    size: nil
                )
            )
            for index in 0..<Self.largeFolderItemCount {
                let name = String(format: "synthetic-%05d.jpg", index)
                let id = largeFolderID.appending(name)
                largeChildIDs.append(id)
                allItems.append(
                    MTPItem(
                        id: id,
                        storageID: Self.storageID,
                        parentID: largeFolderID,
                        name: name,
                        kind: .file,
                        size: UInt64(1_000 + index),
                        modificationDate: Date(timeIntervalSince1970: 1_700_000_000)
                    )
                )
            }
        }

        var children: [MTPItemID: [MTPItemID]] = [
            FixtureIDs.internalStorage: [FixtureIDs.dcim, FixtureIDs.download],
            FixtureIDs.dcim: [FixtureIDs.camera],
            FixtureIDs.camera: [FixtureIDs.image1, FixtureIDs.image2],
            FixtureIDs.download: [FixtureIDs.hello],
        ]
        if !largeChildIDs.isEmpty {
            children[FixtureIDs.internalStorage]?.append(largeFolderID)
            children[largeFolderID] = largeChildIDs
        }
        store = FakeMTPStore(
            items: allItems,
            rootItemIDs: [FixtureIDs.internalStorage],
            childIDsByParent: children,
            contentsByID: [
                FixtureIDs.image1: firstJPEG.map(FakeFixtureContents.data) ?? .generationFailed,
                FixtureIDs.image2: secondJPEG.map(FakeFixtureContents.data) ?? .generationFailed,
                FixtureIDs.hello: .data(helloData),
            ]
        )
    }

    static func helloText(for variant: Variant) -> String {
        "Hello from \(variant.rawValue) via mac-mtp.\n"
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? {
        store.item(for: id)
    }

    func rootItems() async throws -> [MTPItem] {
        store.rootItems()
    }

    func workingSetItems() async throws -> [MTPItem] {
        // Deliberately just the storage roots, matching LibMTPBackend. Walking
        // the whole tree here made the fixtures useless for measuring folder
        // browsing: fileproviderd ingested every item at connect, so a large
        // folder was already in the replica before Finder ever opened it and
        // appeared fast for a reason no real device shares.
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
        guard requestedItem.kind == .file, let contents = store.contents(of: id) else {
            throw MTPBackendError.contentsUnavailable(id)
        }

        guard case .data(let data) = contents else {
            throw MTPBackendError.contentGenerationFailed(id)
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
              case .data(let data)? = store.contents(of: id),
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
            storageID: parent.storageID,
            parentID: parent,
            name: name,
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
            storageID: parent.storageID,
            parentID: parent,
            name: name,
            kind: .file,
            size: UInt64(data.count),
            modificationDate: Date()
        )
        store.insert(file, in: parent, contents: .data(data))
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
        store.replaceContents(of: id, with: .data(data))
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

    private static func makeJPEG(seed: Int) -> Data? {
        let width = 96
        let height = 64
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        let baseHue = CGFloat(seed) * 0.17
        context.setFillColor(
            red: 0.12 + baseHue,
            green: 0.30,
            blue: 0.72 - baseHue / 2,
            alpha: 1
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.setFillColor(red: 0.95, green: 0.75 - baseHue, blue: 0.20 + baseHue, alpha: 1)
        context.fill(CGRect(x: 12 + seed * 5, y: 10, width: 52, height: 28))

        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.86)
        context.fillEllipse(in: CGRect(x: 54 - seed * 3, y: 34, width: 24, height: 24))

        guard let image = context.makeImage(),
              let output = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let destination = CGImageDestinationCreateWithData(
                  output,
                  "public.jpeg" as CFString,
                  1,
                  nil
              )
        else {
            return nil
        }

        let properties = [kCGImageDestinationLossyCompressionQuality: 0.84] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }

        return output as Data
    }
}

enum FakeFixtureContents: Sendable {
    case data(Data)
    case generationFailed
}

/// The fixture tree's mutable state, shared by every copy of the struct that
/// wraps it.
private final class FakeMTPStore: @unchecked Sendable {
    private let lock = NSLock()
    private let rootItemIDs: [MTPItemID]
    private var itemsByID: [MTPItemID: MTPItem]
    private var childIDsByParent: [MTPItemID: [MTPItemID]]
    private var contentsByID: [MTPItemID: FakeFixtureContents]

    init(
        items: [MTPItem],
        rootItemIDs: [MTPItemID],
        childIDsByParent: [MTPItemID: [MTPItemID]],
        contentsByID: [MTPItemID: FakeFixtureContents]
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

    func contents(of id: MTPItemID) -> FakeFixtureContents? {
        lock.withLock { contentsByID[id] }
    }

    func insert(_ item: MTPItem, in parent: MTPItemID, contents: FakeFixtureContents?) {
        lock.withLock {
            itemsByID[item.id] = item
            childIDsByParent[parent, default: []].append(item.id)
            contentsByID[item.id] = contents
        }
    }

    func replaceContents(of id: MTPItemID, with contents: FakeFixtureContents) {
        lock.withLock {
            contentsByID[id] = contents
            guard let existing = itemsByID[id] else { return }
            let size: UInt64?
            if case .data(let data) = contents {
                size = UInt64(data.count)
            } else {
                size = nil
            }
            itemsByID[id] = MTPItem(
                id: existing.id,
                storageID: existing.storageID,
                parentID: existing.parentID,
                name: existing.name,
                kind: existing.kind,
                size: size,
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
                    storageID: movedID.storageID,
                    parentID: movedID.parent,
                    name: movedID.name ?? item.name,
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
