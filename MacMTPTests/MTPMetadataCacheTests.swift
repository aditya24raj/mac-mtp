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
        XCTAssertNotNil(cache.item(for: MTPItemID(objectID: 1_019)))
        XCTAssertNil(cache.item(for: MTPItemID(objectID: 1_000)))
    }

    func testLookupProtectsAnItemFromEviction() throws {
        let cache = makeCache(maximumItems: 10)
        cache.merge((0..<9).map(makeFile(index:)))

        // Browsing this item makes it the most recently used entry.
        XCTAssertNotNil(cache.item(for: MTPItemID(objectID: 1_000)))

        cache.merge((9..<14).map(makeFile(index:)))

        XCTAssertNotNil(cache.item(for: MTPItemID(objectID: 1_000)))
        XCTAssertNil(cache.item(for: MTPItemID(objectID: 1_001)))
    }

    func testFlushedSnapshotIsReloadedByAFreshCache() throws {
        let cache = makeCache()
        cache.merge([makeFile(index: 7)])
        cache.flush()
        cache.waitForPendingWrites()

        // A relaunched extension must still resolve the container synchronously.
        let reloaded = makeCache()
        let item = try XCTUnwrap(reloaded.item(for: MTPItemID(objectID: 1_007)))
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

    private func makeCache(
        rootName: String = "Internal shared storage",
        maximumItems: Int = 20_000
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
            snapshotURL: directoryURL.appendingPathComponent("metadata.json", isDirectory: false),
            maximumItems: maximumItems
        )
    }

    private func makeFile(index: Int) -> MTPItem {
        MTPItem(
            id: MTPItemID(objectID: UInt32(1_000 + index)),
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID),
            name: String(format: "file-%04d.txt", index),
            kind: .file,
            size: UInt64(index)
        )
    }
}
