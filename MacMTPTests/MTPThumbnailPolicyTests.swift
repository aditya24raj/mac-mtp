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
        let clock = Clock()
        let policy = MTPThumbnailPolicy(
            failuresBeforeBackingOff: 8,
            graceInterval: 30,
            now: { clock.now }
        )

        // A responder is only worth diagnosing once first contact — where a run
        // of misses means nothing — has passed.
        XCTAssertEqual(policy.decision(for: file(named: "IMG_first.jpg")), .ask)
        clock.advance(by: 31)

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
            graceInterval: 30,
            backOffInterval: 60,
            now: { clock.now }
        )

        XCTAssertEqual(policy.decision(for: file(named: "IMG_0000.jpg")), .ask)
        clock.advance(by: 31)

        _ = policy.recordMiss(for: file(named: "IMG_0001.jpg"))
        _ = policy.recordMiss(for: file(named: "IMG_0002.jpg"))
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .skip)

        clock.advance(by: 59)
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .skip)

        clock.advance(by: 2)
        XCTAssertEqual(policy.decision(for: file(named: "IMG_0003.jpg")), .ask)
    }

    /// The reported failure: eight misses in the first seconds after connect —
    /// a phone still waking, locked, or busy with the listing of the folder
    /// just opened — turned every icon generic for the rest of the session.
    /// Nothing had succeeded yet, so `hasProvidedPreview` could not help, and
    /// each expiry re-armed on the next eight.
    func testTheFirstBurstAfterConnectIsNotEvidenceAboutTheDevice() {
        let clock = Clock()
        let policy = MTPThumbnailPolicy(
            failuresBeforeBackingOff: 8,
            failuresBeforeBackingOffDuringGrace: 60,
            graceInterval: 30,
            now: { clock.now }
        )

        for index in 0..<40 {
            let photo = file(named: "IMG_\(index).jpg")
            XCTAssertEqual(policy.decision(for: photo), .ask)
            XCTAssertFalse(
                policy.recordMiss(for: photo),
                "A run of misses during first contact must not disable previews"
            )
        }

        XCTAssertEqual(policy.decision(for: file(named: "IMG_late.jpg")), .ask)

        // The phone finishes waking and answers, which settles it for good.
        policy.recordPreview()
        clock.advance(by: 31)
        for index in 0..<40 {
            XCTAssertFalse(policy.recordMiss(for: file(named: "IMG_woken_\(index).jpg")))
        }
        XCTAssertEqual(policy.decision(for: file(named: "IMG_final.jpg")), .ask)
    }

    /// The grace window is a delay, not an exemption: a responder that truly
    /// has no `GetThumb` must still stop costing a round trip per item.
    func testADeviceThatKeepsMissingPastFirstContactStillBacksOff() {
        let clock = Clock()
        let policy = MTPThumbnailPolicy(
            failuresBeforeBackingOff: 8,
            failuresBeforeBackingOffDuringGrace: 60,
            graceInterval: 30,
            now: { clock.now }
        )

        for index in 0..<40 {
            XCTAssertFalse(policy.recordMiss(for: file(named: "IMG_\(index).jpg")))
        }

        clock.advance(by: 31)
        for index in 0..<7 {
            XCTAssertFalse(policy.recordMiss(for: file(named: "IMG_late_\(index).jpg")))
        }
        XCTAssertTrue(
            policy.recordMiss(for: file(named: "IMG_late_7.jpg")),
            "Past first contact the ordinary threshold applies again"
        )
        XCTAssertEqual(policy.decision(for: file(named: "IMG_after.jpg")), .skip)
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
