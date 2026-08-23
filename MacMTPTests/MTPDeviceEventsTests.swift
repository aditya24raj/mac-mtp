import Foundation
import XCTest

/// Covers what a device event means once it has been read off the wire: which
/// folder it invalidates, and what happens when there are too many to say.
///
/// The reading itself needs libmtp and a phone, and is measured rather than
/// tested — see the events section of the README.
final class MTPDeviceEventsTests: XCTestCase {
    private let storageID: UInt32 = 0x0001_0001
    private let otherStorageID: UInt32 = 0x0002_0001

    private var root: MTPItemID { MTPItemID(storageID: storageID) }
    private var camera: MTPItemID { root.appending("DCIM").appending("Camera") }
    private var dcim: MTPItemID { root.appending("DCIM") }

    private var storageRoots: [UInt32: MTPItemID] {
        [storageID: root, otherStorageID: MTPItemID(storageID: otherStorageID)]
    }

    // MARK: - The queue

    func testEventsSurviveUntilSomethingDrainsThem() {
        let queue = MTPDeviceEventQueue()
        queue.append(.objectAdded(handle: 1957))
        queue.append(.objectRemoved(handle: 1957))
        queue.append(.objectAdded(handle: 1958))

        let batch = queue.drain()

        XCTAssertEqual(
            batch.events,
            [.objectAdded(handle: 1957), .objectRemoved(handle: 1957), .objectAdded(handle: 1958)]
        )
        XCTAssertFalse(batch.overflowed)
        XCTAssertTrue(queue.drain().isEmpty)
    }

    /// Somebody copying a few thousand files onto the phone from elsewhere
    /// sends one event each. Past the limit the handles stop being worth
    /// keeping, because every cached folder is going to be re-read anyway.
    func testABurstTooLargeToAttributeIsReportedAsOverflow() {
        let queue = MTPDeviceEventQueue(limit: 4)
        for handle in UInt32(1)...UInt32(10) {
            queue.append(.objectAdded(handle: handle))
        }

        let batch = queue.drain()

        XCTAssertEqual(batch.events.count, 4)
        XCTAssertTrue(batch.overflowed)
        XCTAssertFalse(batch.isEmpty)
        // The overflow is not sticky: the next batch reports itself honestly.
        XCTAssertFalse(queue.drain().overflowed)
    }

    // MARK: - Resolving a handle to a folder

    func testAnObjectAddedToABrowsedFolderRefreshesThatFolder() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [MTPAddedObject(handle: 1958, parentHandle: 27, storageID: storageID)],
            removed: [],
            storageChanged: false,
            snapshots: [cameraSnapshot(), dcimSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [camera])
    }

    /// A responder reports an object sitting at the top of a storage with
    /// parent 0, and that is not a handle any listing will ever contain.
    func testAnObjectAddedAtAStorageRootRefreshesTheRoot() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [MTPAddedObject(handle: 4001, parentHandle: 0, storageID: storageID)],
            removed: [],
            storageChanged: false,
            snapshots: [cameraSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [root])
    }

    /// Nobody has opened this folder, so nothing is showing a listing of it and
    /// the first read of it will see the new object anyway.
    func testAChangeInAFolderNobodyHasBrowsedIsIgnored() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [MTPAddedObject(handle: 5000, parentHandle: 9999, storageID: storageID)],
            removed: [7777],
            storageChanged: false,
            snapshots: [cameraSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertTrue(folders.isEmpty)
    }

    func testARemovedObjectRefreshesTheFolderThatListedIt() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [],
            removed: [1957],
            storageChanged: false,
            snapshots: [cameraSnapshot(includingHandle: 1957), dcimSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [camera])
    }

    /// A deleted folder invalidates two listings: the one that named it, which
    /// has lost a row, and its own, whose identifiers name nothing now.
    func testARemovedFolderRefreshesBothItselfAndItsParent() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [],
            removed: [27],
            storageChanged: false,
            snapshots: [cameraSnapshot(), dcimSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [dcim, camera])
    }

    func testAStorageChangeRefreshesEveryRoot() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [],
            removed: [],
            storageChanged: true,
            snapshots: [cameraSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, Set(storageRoots.values))
    }

    /// The camera's own sequence, as measured on a Pixel 6a: a pending file
    /// appears, is withdrawn, and the real one is published under a new handle.
    /// The withdrawn handle no longer resolves against the device, so only the
    /// two that name something reach here — and they name one folder.
    func testACameraCaptureRefreshesTheCameraFolderOnce() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [MTPAddedObject(handle: 1958, parentHandle: 27, storageID: storageID)],
            removed: [1957],
            storageChanged: false,
            snapshots: [cameraSnapshot(includingHandle: 1957), dcimSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [camera])
    }

    /// The case that matters after macOS restarts the extension under an open
    /// Finder window: nothing is cached, so no handle matches anything, and the
    /// only usable answer is the one the device spelled out.
    func testADeviceResolvedPathRefreshesItsFolderWithNothingCached() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [
                MTPAddedObject(
                    handle: 2020,
                    parentHandle: 27,
                    storageID: storageID,
                    parentPath: camera
                )
            ],
            removed: [],
            storageChanged: false,
            snapshots: [],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [camera])
    }

    /// A path the device spelled out is preferred over the handle, which may
    /// name something else entirely on a responder that renumbers.
    func testADeviceResolvedPathWinsOverAStaleHandleMatch() {
        let folders = MTPEventFolderResolution.foldersToRefresh(
            added: [
                MTPAddedObject(
                    handle: 2020,
                    parentHandle: 27,
                    storageID: storageID,
                    parentPath: root.appending("Download")
                )
            ],
            removed: [],
            storageChanged: false,
            snapshots: [cameraSnapshot(), dcimSnapshot()],
            storageRoots: storageRoots
        )

        XCTAssertEqual(folders, [root.appending("Download")])
    }

    // MARK: - Retrying a re-read that found nothing

    /// The device does not invent events, so a re-read that found nothing was
    /// almost certainly too early — the new object is not enumerable the
    /// instant it is announced.
    func testAReadThatFoundNothingEarnsOneMoreLook() {
        let policy = MTPRefreshRetryPolicy()
        policy.report([camera])

        let generation = policy.outcome(of: camera, foundChanges: false)

        XCTAssertNotNil(generation)
        XCTAssertTrue(policy.isCurrent(camera, generation: generation!))
    }

    func testAReadThatFoundSomethingIsDoneWith() {
        let policy = MTPRefreshRetryPolicy()
        policy.report([camera])

        XCTAssertNil(policy.outcome(of: camera, foundChanges: true))
        XCTAssertFalse(policy.isCurrent(camera, generation: 1))
    }

    /// The termination rule, and the reason this is a type rather than a few
    /// lines inside the backend. An empty read is exactly what schedules a
    /// retry, so a retry that renewed its own budget would re-read the folder
    /// every few seconds for as long as the phone stayed plugged in.
    func testARetryThatAlsoFoundNothingStops() {
        let policy = MTPRefreshRetryPolicy()
        policy.report([camera])
        _ = policy.outcome(of: camera, foundChanges: false)

        // The retry reports itself, and must not renew the budget.
        policy.report([camera], allowsRetry: false)

        XCTAssertNil(policy.outcome(of: camera, foundChanges: false))
    }

    /// A folder gets one extra read per event, not one ever: a second capture
    /// while the first is still settling is entitled to its own retry.
    func testAFreshEventRenewsTheBudget() {
        let policy = MTPRefreshRetryPolicy()
        policy.report([camera])
        _ = policy.outcome(of: camera, foundChanges: false)

        policy.report([camera])

        XCTAssertNotNil(policy.outcome(of: camera, foundChanges: false))
    }

    /// A retry scheduled before a newer event arrived would be a third read of
    /// a folder that has already had two.
    func testARetryOvertakenByANewerEventIsAbandoned() {
        let policy = MTPRefreshRetryPolicy()
        policy.report([camera])
        let scheduled = policy.outcome(of: camera, foundChanges: false)

        policy.report([camera])

        XCTAssertFalse(policy.isCurrent(camera, generation: scheduled!))
    }

    /// Only folders the device reported are tracked; an enumeration refreshing
    /// a stale folder must not pick up a retry it never asked for.
    func testAFolderNobodyReportedIsNotRetried() {
        let policy = MTPRefreshRetryPolicy()

        XCTAssertNil(policy.outcome(of: camera, foundChanges: false))
    }

    // MARK: - Fixtures

    /// `DCIM/Camera` as a listing of it would leave things: photos by handle,
    /// none of them containers.
    private func cameraSnapshot(includingHandle extra: UInt32? = nil) -> MTPFolderHandleSnapshot {
        var handles: [String: UInt32] = [
            "PXL_20260822_090000000.jpg": 1950,
            "PXL_20260822_090500000.jpg": 1951
        ]
        if let extra {
            handles["PXL_20260822_183000000.jpg"] = extra
        }
        return MTPFolderHandleSnapshot(
            folder: camera,
            handlesByName: handles,
            containerNames: []
        )
    }

    /// `DCIM`, which holds `Camera` under handle 27.
    private func dcimSnapshot() -> MTPFolderHandleSnapshot {
        MTPFolderHandleSnapshot(
            folder: dcim,
            handlesByName: ["Camera": 27],
            containerNames: ["Camera"]
        )
    }
}
