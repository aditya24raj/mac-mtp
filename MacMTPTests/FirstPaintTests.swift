import Foundation
import XCTest

/// Covers what a folder's first paint waits on that can be measured without a
/// phone: what the first chunk is spent on, what the single USB queue lets
/// overtake what, and what the extension pays before it can answer at all.
final class FirstPaintTests: XCTestCase {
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

    // MARK: - What overtakes what on the one USB queue

    func testAnInteractiveRequestOvertakesDeferrableWorkAlreadyQueued() {
        let scheduler = MTPUSBScheduler(queue: DispatchQueue(label: "test.usb.lanes"))
        let order = OrderRecorder()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "every operation ran")
        finished.expectedFulfillmentCount = 4

        // Holds the scheduler so the rest queue behind it. This is the situation
        // the lanes are for: a screenful of previews outstanding at the moment a
        // folder is opened.
        scheduler.enqueue(lane: .deferrable) {
            order.record("preview-in-flight")
            started.signal()
            release.wait()
            finished.fulfill()
        }
        started.wait()

        for index in 0..<2 {
            scheduler.enqueue(lane: .deferrable) {
                order.record("preview-\(index)")
                finished.fulfill()
            }
        }
        scheduler.enqueue(lane: .interactive) {
            order.record("folder-listing")
            finished.fulfill()
        }

        release.signal()
        wait(for: [finished], timeout: 5)

        XCTAssertEqual(
            order.values,
            ["preview-in-flight", "folder-listing", "preview-0", "preview-1"],
            "an opened folder waits for the operation in flight, never for the backlog"
        )
    }

    /// The drain hands off between "still running" and "nothing left" under a
    /// lock, and a lost wake-up there would strand an operation forever rather
    /// than merely reorder one.
    func testEveryQueuedOperationRunsExactlyOnceWhileLanesInterleave() {
        let scheduler = MTPUSBScheduler(queue: DispatchQueue(label: "test.usb.handoff"))
        let order = OrderRecorder()
        let operations = 200
        let finished = expectation(description: "every operation ran")
        finished.expectedFulfillmentCount = operations

        DispatchQueue.concurrentPerform(iterations: operations) { index in
            scheduler.enqueue(lane: index.isMultiple(of: 2) ? .interactive : .deferrable) {
                order.record("op-\(index)")
                finished.fulfill()
            }
        }

        wait(for: [finished], timeout: 10)
        XCTAssertEqual(Set(order.values).count, operations)
    }

    // MARK: - What the extension pays before it can answer

    /// The snapshot is decoded inside the extension's initializer, so a cold
    /// open cannot start until this finishes. Bounded at 20,000 items, which is
    /// what this measures; it asserts only that the decode is complete, since a
    /// wall-clock ceiling would be a flaky test rather than a useful one.
    func testFullSnapshotDecodeIsTheFixedCostOfACodeOpen() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("FirstPaintTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let snapshotURL = directoryURL.appendingPathComponent("metadata.json", isDirectory: false)

        let root = MTPItem(
            id: MTPItemID(storageID: storageID),
            storageID: storageID,
            parentID: nil,
            name: "Internal shared storage",
            kind: .storage,
            size: nil
        )
        let folderID = MTPItemID(storageID: storageID).appending("DCIM").appending("Camera")
        let stored = (0..<20_000).map { index in
            MTPItem(
                id: folderID.appending(String(format: "IMG_%05d.jpg", index)),
                storageID: storageID,
                parentID: folderID,
                name: String(format: "IMG_%05d.jpg", index),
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
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID),
            name: name,
            kind: .folder,
            size: nil
        )
    }
}

private final class OrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var values: [String] { lock.withLock { recorded } }

    func record(_ value: String) {
        lock.withLock { recorded.append(value) }
    }
}
