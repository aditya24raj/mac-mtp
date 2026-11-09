import Foundation
import XCTest

/// Covers what a folder's first paint waits on that can be measured without a
/// phone: listing order and the cost of loading the metadata snapshot.
final class ReadPerformanceTests: XCTestCase {
    private let storageID: UInt32 = 0x0001_0001

    // MARK: - What the first chunk is spent on

    /// The names are the ones measured on a Pixel 6a's storage root, where a
    /// chunk of five bought a single visible folder.
    func testHiddenEntriesSortLastSoAFirstChunkPaysOutInRows() {
        let names = [
            ".$Trash$", ".mixplorer", ".recycle", ".trash-storage",
            "Alarms", "Android", "DCIM", "Download", "Movies", "Music"
        ]
        let sorted = names.map(makeItem(named:)).sorted(by: MTPItem.precedesInFolderListing)

        let firstFive = sorted.prefix(5).map(\.name)
        XCTAssertEqual(
            firstFive,
            ["Alarms", "Android", "DCIM", "Download", "Movies"],
            "a chunk sized in items has to buy that many rows"
        )
        XCTAssertEqual(
            sorted.suffix(4).map(\.name),
            [".$Trash$", ".mixplorer", ".recycle", ".trash-storage"],
            "hidden entries belong at the end of a fill, where nothing waits on them"
        )
    }

    func testEntriesKeepTheirNameOrderWithinVisibleAndHidden() {
        let sorted = ["b", ".b", "a", ".a", "B"]
            .map(makeItem(named:))
            .sorted(by: MTPItem.precedesInFolderListing)

        XCTAssertEqual(sorted.map(\.name), ["a", "b", "B", ".a", ".b"])
    }

    func testOnlyADotPrefixCountsAsHidden() {
        XCTAssertTrue(makeItem(named: ".nomedia").isHiddenInFinder)
        XCTAssertFalse(makeItem(named: "IMG_0001.jpg").isHiddenInFinder)
        XCTAssertFalse(makeItem(named: "Download").isHiddenInFinder)
    }

    // MARK: - What the extension pays before it can answer

    /// The snapshot is decoded inside the extension's initializer, so a cold
    /// open cannot start until this finishes. Bounded at 20,000 items, which is
    /// what this measures; it asserts only that the decode is complete, since a
    /// wall-clock ceiling would be a flaky test rather than a useful one.
    func testFullSnapshotDecodeIsTheFixedCostOfACodeOpen() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ReadPerformanceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let snapshotURL = directoryURL.appendingPathComponent("metadata.json", isDirectory: false)

        let root = MTPItem(
            storageID: storageID,
            name: "Internal shared storage"
        )
        let folderID = MTPItemID(storageID: storageID).appending("DCIM").appending("Camera")
        let stored = (0..<20_000).map { index in
            MTPItem(
                id: folderID.appending(String(format: "IMG_%05d.jpg", index)),
                kind: .file,
                size: UInt64(index),
                modificationDate: Date(timeIntervalSince1970: 1_735_689_600)
            )
        }
        // Written through the cache so the file is in exactly the shape the
        // extension will find on disk, rather than a hand-rolled copy of the
        // persisted format that could drift away from it.
        let writer = MTPMetadataCache(rootItems: [root], snapshotURL: snapshotURL)
        writer.merge(stored)
        writer.flush()
        writer.waitForPendingWrites()

        var loaded: MTPMetadataCache?
        measure {
            loaded = MTPMetadataCache(rootItems: [root], snapshotURL: snapshotURL)
        }

        let cache = try XCTUnwrap(loaded)
        XCTAssertNotNil(cache.item(for: folderID.appending("IMG_19999.jpg")))
        XCTAssertEqual(cache.rootItems().map(\.id), [root.id])
    }

    // MARK: - Helpers

    private func makeItem(named name: String) -> MTPItem {
        MTPItem(
            id: MTPItemID(storageID: storageID).appending(name),
            kind: .folder,
            size: nil
        )
    }
}
