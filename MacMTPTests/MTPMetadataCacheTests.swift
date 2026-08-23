import Foundation
import XCTest

final class MTPMetadataCacheTests: XCTestCase {
    private let storageID: UInt32 = 0x0001_0001
    private var directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())

    override func setUpWithError() throws {
        directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPMetadataCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    func testEvictionBoundsTheSnapshotAndAlwaysKeepsStorageRoots() throws {
        let cache = makeCache(maximumItems: 10)

        cache.merge((0..<20).map(makeFile(index:)))

        let retained = cache.allItems()
        XCTAssertLessThanOrEqual(retained.count, 10)
        XCTAssertEqual(cache.rootItems().map(\.id), [MTPItemID(storageID: storageID)])
        XCTAssertNotNil(cache.item(for: MTPItemID(storageID: storageID)))

        // The most recently learned metadata is what Finder is browsing now.
        XCTAssertNotNil(cache.item(for: fileID(index: 19)))
        XCTAssertNil(cache.item(for: fileID(index: 0)))
    }

    func testLookupProtectsAnItemFromEviction() throws {
        let cache = makeCache(maximumItems: 10)
        cache.merge((0..<9).map(makeFile(index:)))

        // Browsing this item makes it the most recently used entry.
        XCTAssertNotNil(cache.item(for: fileID(index: 0)))

        cache.merge((9..<14).map(makeFile(index:)))

        XCTAssertNotNil(cache.item(for: fileID(index: 0)))
        XCTAssertNil(cache.item(for: fileID(index: 1)))
    }

    func testFlushedSnapshotIsReloadedByAFreshCache() throws {
        let cache = makeCache()
        cache.merge([makeFile(index: 7)])
        cache.flush()
        cache.waitForPendingWrites()

        // A relaunched extension must still resolve the container synchronously.
        let reloaded = makeCache()
        let item = try XCTUnwrap(reloaded.item(for: fileID(index: 7)))
        XCTAssertEqual(item.name, "file-0007.txt")
        XCTAssertEqual(reloaded.rootItems().count, 1)
    }

    func testAStaleSnapshotNeverOutranksTheCurrentStorageRoots() throws {
        let cache = makeCache(rootName: "Old name")
        cache.merge([makeFile(index: 1)])
        cache.flush()
        cache.waitForPendingWrites()

        let reloaded = makeCache(rootName: "Internal shared storage")
        XCTAssertEqual(reloaded.rootItems().first?.name, "Internal shared storage")
    }

    func testReloadingFromDiskRestoresEveryFieldTheIdentifierCannotSupply() throws {
        let folderID = MTPItemID(storageID: storageID)
            .appending("DCIM")
            .appending("100% Camera")
        let items = [
            MTPItem(
                id: folderID,
                storageID: storageID,
                parentID: folderID.parent,
                name: "100% Camera",
                kind: .folder,
                size: nil
            ),
            MTPItem(
                id: folderID.appending("IMG_0001.jpg"),
                storageID: storageID,
                parentID: folderID,
                name: "IMG_0001.jpg",
                kind: .file,
                size: 4096,
                modificationDate: Date(timeIntervalSince1970: 1_735_689_600)
            )
        ]

        let writer = makeCache()
        writer.merge(items)
        writer.flush()
        writer.waitForPendingWrites()

        // The snapshot stores only what an identifier cannot supply, so the
        // storage, the parent and the name are rebuilt on the way back in. A
        // name carrying the escape character is included because that is the
        // one component whose round trip is not a plain copy.
        let reloaded = makeCache()
        for original in items {
            XCTAssertEqual(reloaded.item(for: original.id), original)
        }
        XCTAssertEqual(reloaded.rootItems().map(\.name), ["Internal shared storage"])
    }

    func testSnapshotPastItsLifetimeIsNotReadAndIsDeleted() throws {
        let cache = makeCache()
        let items = (0..<3).map(makeFile(index:))
        cache.merge(items)
        cache.flush()
        cache.waitForPendingWrites()
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))

        // An index of somebody's phone is not something to keep around on the
        // chance it is still accurate, so an expired one is deleted rather than
        // skipped: ignoring it would leave the data with none of the benefit.
        let lifetime: TimeInterval = 3600
        let reloaded = makeCache(
            snapshotLifetime: lifetime,
            now: Date().addingTimeInterval(lifetime + 60)
        )

        XCTAssertNil(reloaded.item(for: fileID(index: 0)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        // The roots are handed in rather than read, so they survive.
        XCTAssertEqual(reloaded.rootItems().map(\.id), [MTPItemID(storageID: storageID)])
    }

    func testSnapshotInsideItsLifetimeIsStillRead() throws {
        let cache = makeCache()
        let items = (0..<3).map(makeFile(index:))
        cache.merge(items)
        cache.flush()
        cache.waitForPendingWrites()

        let lifetime: TimeInterval = 3600
        let reloaded = makeCache(
            snapshotLifetime: lifetime,
            now: Date().addingTimeInterval(lifetime / 2)
        )

        for original in items {
            XCTAssertEqual(reloaded.item(for: original.id), original)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    private func makeCache(
        rootName: String = "Internal shared storage",
        maximumItems: Int = 20_000,
        snapshotLifetime: TimeInterval = MTPDeviceRegistry.metadataSnapshotLifetime,
        now: Date = Date()
    ) -> MTPMetadataCache {
        MTPMetadataCache(
            rootItems: [
                MTPItem(
                    id: MTPItemID(storageID: storageID),
                    storageID: storageID,
                    parentID: nil,
                    name: rootName,
                    kind: .storage,
                    size: nil
                )
            ],
            snapshotURL: snapshotURL,
            maximumItems: maximumItems,
            snapshotLifetime: snapshotLifetime,
            now: now
        )
    }

    private var snapshotURL: URL {
        directoryURL.appendingPathComponent("metadata.json", isDirectory: false)
    }

    private func fileID(index: Int) -> MTPItemID {
        MTPItemID(storageID: storageID).appending(String(format: "file-%04d.txt", index))
    }

    private func makeFile(index: Int) -> MTPItem {
        MTPItem(
            id: fileID(index: index),
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID),
            name: String(format: "file-%04d.txt", index),
            kind: .file,
            size: UInt64(index)
        )
    }
}
