import Foundation
import XCTest

final class MTPMetadataCacheTests: XCTestCase {
    private let storageID: UInt32 = 0x0001_0001

    func testEvictionBoundsTheCacheAndAlwaysKeepsStorageRoots() {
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

    func testLookupProtectsAnItemFromEviction() {
        let cache = makeCache(maximumItems: 10)
        cache.merge((0..<9).map(makeFile(index:)))

        // Browsing this item makes it the most recently used entry.
        XCTAssertNotNil(cache.item(for: fileID(index: 0)))

        cache.merge((9..<14).map(makeFile(index:)))

        XCTAssertNotNil(cache.item(for: fileID(index: 0)))
        XCTAssertNil(cache.item(for: fileID(index: 1)))
    }

    func testRootItemsPreserveTheCurrentStorageName() {
        let cache = makeCache(rootName: "Internal shared storage")
        XCTAssertEqual(cache.rootItems().map(\.name), ["Internal shared storage"])
    }

    private func makeCache(
        rootName: String = "Internal shared storage",
        maximumItems: Int = 20_000
    ) -> MTPMetadataCache {
        MTPMetadataCache(
            rootItems: [
                MTPItem(
                    storageID: storageID,
                    name: rootName
                )
            ],
            maximumItems: maximumItems
        )
    }

    private func fileID(index: Int) -> MTPItemID {
        MTPItemID(storageID: storageID).appending(String(format: "file-%04d.txt", index))
    }

    private func makeFile(index: Int) -> MTPItem {
        MTPItem(
            id: fileID(index: index),
            kind: .file,
            size: UInt64(index)
        )
    }
}
