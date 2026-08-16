import Foundation
import XCTest

final class MTPThumbnailPolicyTests: XCTestCase {
    private let storageID: UInt32 = 0x0001_0001

    func testContainersAreNeverAskedForAPreview() {
        let policy = MTPThumbnailPolicy()

        XCTAssertEqual(policy.decision(for: folder(named: "DCIM")), .skip)
        XCTAssertEqual(policy.decision(for: storage()), .skip)
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0001.jpg")), .ask)
    }

    /// The reported failure: opening a folder of downloads made every later
    /// folder come up with no previews at all. None of those files ever had a
    /// preview to give, so none of them says anything about the device.
    func testAFolderOfNonMediaFilesDoesNotBackOffTheDevice() {
        let policy = MTPThumbnailPolicy(failuresBeforeBackingOff: 8)

        for index in 0..<17 {
            let item = file(named: "document-\(index).pdf")
            XCTAssertEqual(policy.decision(for: item), .ask)
            XCTAssertFalse(policy.recordMiss(for: item))
        }

        XCTAssertEqual(policy.decision(for: file(named: "IMG_0001.jpg")), .ask)
    }

    func testAFileWithoutAPreviewIsOnlyAskedOnce() {
        let policy = MTPThumbnailPolicy()
        let archive = file(named: "backup.zip")

        XCTAssertEqual(policy.decision(for: archive), .ask)
        _ = policy.recordMiss(for: archive)

        XCTAssertEqual(policy.decision(for: archive), .skip)
        XCTAssertEqual(policy.decision(for: file(named: "other.zip")), .ask)
    }

    func testRememberedMissesStayBounded() {
        let policy = MTPThumbnailPolicy(maximumRememberedMisses: 4)

        for index in 0..<6 {
            _ = policy.recordMiss(for: file(named: "file-\(index).bin"))
        }

        // The oldest entries are dropped; the newest are still remembered.
        XCTAssertEqual(policy.decision(for: file(named: "file-0.bin")), .ask)
        XCTAssertEqual(policy.decision(for: file(named: "file-1.bin")), .ask)
        XCTAssertEqual(policy.decision(for: file(named: "file-5.bin")), .skip)
    }

    func testMissesOnMediaStillBackOffADeviceThatCannotAnswer() {
        let policy = MTPThumbnailPolicy(failuresBeforeBackingOff: 8)

        for index in 0..<7 {
            let photo = file(named: "IMG_000\(index).jpg")
            XCTAssertEqual(policy.decision(for: photo), .ask)
            XCTAssertFalse(policy.recordMiss(for: photo))
        }

        let last = file(named: "IMG_0007.jpg")
        XCTAssertTrue(policy.recordMiss(for: last), "Backing off is reported once")
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0008.jpg")), .skip)
    }

    func testOnePreviewSettlesThatTheDeviceCanAnswer() {
        // A locked or contended phone returns a run of misses that says nothing
        // about whether it implements the request. Once it has answered even
        // once, no run of misses may take previews away again.
        let policy = MTPThumbnailPolicy(failuresBeforeBackingOff: 8)

        for index in 0..<7 {
            _ = policy.recordMiss(for: file(named: "IMG_000\(index).jpg"))
        }
        policy.recordPreview()
        for index in 8..<40 {
            XCTAssertFalse(
                policy.recordMiss(for: file(named: "IMG_00\(index).jpg")),
                "A device that has answered must never be backed off"
            )
        }

        XCTAssertEqual(policy.decision(for: file(named: "IMG_0040.jpg")), .ask)
    }

    func testBackingOffExpires() {
        let clock = Clock()
        let policy = MTPThumbnailPolicy(
            failuresBeforeBackingOff: 2,
            backOffInterval: 60,
            now: { clock.now }
        )

        _ = policy.recordMiss(for: file(named: "IMG_0001.jpg"))
        _ = policy.recordMiss(for: file(named: "IMG_0002.jpg"))
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .skip)

        clock.advance(by: 59)
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .skip)

        clock.advance(by: 2)
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .ask)
    }

    // MARK: - Fixtures

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var current = Date(timeIntervalSince1970: 1_700_000_000)

        var now: Date { lock.withLock { current } }

        func advance(by interval: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(interval) }
        }
    }

    private func file(named name: String) -> MTPItem {
        MTPItem(
            id: MTPItemID(storageID: storageID, components: ["Download", name]),
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID, components: ["Download"]),
            name: name,
            kind: .file,
            size: 1024
        )
    }

    private func folder(named name: String) -> MTPItem {
        MTPItem(
            id: MTPItemID(storageID: storageID, components: [name]),
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID),
            name: name,
            kind: .folder,
            size: nil
        )
    }

    private func storage() -> MTPItem {
        MTPItem(
            id: MTPItemID(storageID: storageID),
            storageID: storageID,
            parentID: nil,
            name: "Internal Storage",
            kind: .storage,
            size: nil
        )
    }
}
