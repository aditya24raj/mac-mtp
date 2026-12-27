import Foundation
import XCTest

/// Covers listing order that can be measured without a phone.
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

    // MARK: - Helpers

    private func makeItem(named name: String) -> MTPItem {
        MTPItem(
            id: MTPItemID(storageID: storageID).appending(name),
            kind: .folder,
            size: nil
        )
    }
}
