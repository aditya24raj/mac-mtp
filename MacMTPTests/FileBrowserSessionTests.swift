import XCTest

@MainActor
private final class FakeDeviceAccessCoordinator: DeviceAccessCoordinator {
    private(set) var suspendedCalls: [Bool] = []

    func setDeviceAccessSuspended(_ suspended: Bool) {
        suspendedCalls.append(suspended)
    }
}

private let fixtureDevice = MTPDeviceDescriptor(
    stableID: "mtp-test",
    manufacturer: "Test",
    model: "Test Phone",
    serialNumber: nil,
    vendorID: 0x04e8,
    productID: 0x6860,
    busLocation: 1,
    deviceNumber: 2,
    storages: [],
    availability: .ready,
    statusDetail: nil
)

/// Counts thumbnail requests it forwards, so a test can prove a second
/// lookup for the same item was served from `FileBrowserSession`'s cache
/// rather than reaching the backend again.
private struct CountingThumbnailBackend: MTPBackend, Sendable {
    let wrapped: any MTPBackend
    let counts: ThumbnailCallCounts

    final class ThumbnailCallCounts: @unchecked Sendable {
        private let lock = NSLock()
        private var countsByID: [MTPItemID: Int] = [:]

        func increment(_ id: MTPItemID) {
            lock.withLock { countsByID[id, default: 0] += 1 }
        }

        func count(for id: MTPItemID) -> Int {
            lock.withLock { countsByID[id] ?? 0 }
        }
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? { wrapped.cachedItem(for: id) }
    func rootItems() async throws -> [MTPItem] { try await wrapped.rootItems() }
    func childrenPage(of itemID: MTPItemID, offset: Int, limit: Int) async throws -> MTPItemPage {
        try await wrapped.childrenPage(of: itemID, offset: offset, limit: limit)
    }
    func item(for id: MTPItemID) async throws -> MTPItem { try await wrapped.item(for: id) }
    func fetchContents(of id: MTPItemID, to destination: URL, progress: MTPTransferProgress?) async throws {
        try await wrapped.fetchContents(of: id, to: destination, progress: progress)
    }
    func thumbnail(for id: MTPItemID) async throws -> Data? {
        counts.increment(id)
        return try await wrapped.thumbnail(for: id)
    }
}

final class FileBrowserSessionTests: XCTestCase {
    @MainActor
    func testRootShowsInternalStorage() async {
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: FakeMTPBackend(),
            discoveryController: FakeDeviceAccessCoordinator()
        )
        // The initializer starts empty; `start(for:discoveryController:)`
        // loads the root after connecting, so a test drives that step by hand.
        await session.load()

        XCTAssertEqual(session.items.map(\.name), ["Internal Storage"])
        XCTAssertTrue(session.breadcrumbs.isEmpty)
        XCTAssertNil(session.errorMessage)
    }

    @MainActor
    func testNavigatingIntoNestedFoldersBuildsBreadcrumbsAndListsFixtureImages() async {
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: FakeMTPBackend(),
            discoveryController: FakeDeviceAccessCoordinator()
        )

        let internalStorage = MTPItem(storageID: 0x0001_0001, name: "Internal Storage")
        await session.navigate(into: internalStorage)
        let dcim = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.dcim })
        await session.navigate(into: dcim)
        let camera = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.camera })
        await session.navigate(into: camera)

        XCTAssertEqual(session.breadcrumbs.map(\.name), ["Internal Storage", "DCIM", "Camera"])
        XCTAssertEqual(
            Set(session.items.map(\.id)),
            [FakeMTPBackend.FixtureIDs.image1, FakeMTPBackend.FixtureIDs.image2]
        )
    }

    @MainActor
    func testLoadMoreIfNeededPagesInTheRestOfAFolderAsRowsScrollIntoView() async {
        // A page size of 1 turns the fixture's two-image folder into a
        // two-page folder, so this exercises real pagination without needing
        // a larger fixture.
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: FakeMTPBackend(),
            discoveryController: FakeDeviceAccessCoordinator(),
            pageSize: 1
        )
        let internalStorage = MTPItem(storageID: 0x0001_0001, name: "Internal Storage")
        await session.navigate(into: internalStorage)
        let dcim = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.dcim })
        await session.navigate(into: dcim)
        let camera = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.camera })
        await session.navigate(into: camera)

        XCTAssertEqual(session.items.map(\.id), [FakeMTPBackend.FixtureIDs.image1])

        await session.loadMoreIfNeeded(currentItem: session.items[0])

        XCTAssertEqual(
            session.items.map(\.id),
            [FakeMTPBackend.FixtureIDs.image1, FakeMTPBackend.FixtureIDs.image2]
        )

        // The folder is now exhausted: asking again must not error or loop.
        await session.loadMoreIfNeeded(currentItem: session.items[1])
        XCTAssertEqual(session.items.count, 2)
        XCTAssertNil(session.errorMessage)
    }

    @MainActor
    func testNavigateUpTruncatesBreadcrumbsAndReloadsTheParent() async {
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: FakeMTPBackend(),
            discoveryController: FakeDeviceAccessCoordinator()
        )
        let internalStorage = MTPItem(storageID: 0x0001_0001, name: "Internal Storage")
        await session.navigate(into: internalStorage)
        let dcim = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.dcim })
        await session.navigate(into: dcim)

        await session.navigateUp()

        XCTAssertEqual(session.breadcrumbs.map(\.name), ["Internal Storage"])
        XCTAssertEqual(
            session.items.map(\.id),
            [FakeMTPBackend.FixtureIDs.dcim, FakeMTPBackend.FixtureIDs.download]
        )
    }

    @MainActor
    func testNavigateToBreadcrumbTruncatesToThatPoint() async {
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: FakeMTPBackend(),
            discoveryController: FakeDeviceAccessCoordinator()
        )
        let internalStorage = MTPItem(storageID: 0x0001_0001, name: "Internal Storage")
        await session.navigate(into: internalStorage)
        let dcim = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.dcim })
        await session.navigate(into: dcim)
        let camera = try! XCTUnwrap(session.items.first { $0.id == FakeMTPBackend.FixtureIDs.camera })
        await session.navigate(into: camera)

        await session.navigate(toBreadcrumb: FakeMTPBackend.FixtureIDs.internalStorage)

        XCTAssertEqual(session.breadcrumbs.map(\.name), ["Internal Storage"])
        XCTAssertEqual(
            session.items.map(\.id),
            [FakeMTPBackend.FixtureIDs.dcim, FakeMTPBackend.FixtureIDs.download]
        )
    }

    @MainActor
    func testThumbnailIsNotRefetchedOnASecondLookup() async {
        let counts = CountingThumbnailBackend.ThumbnailCallCounts()
        let session = FileBrowserSession(
            device: fixtureDevice,
            backend: CountingThumbnailBackend(wrapped: FakeMTPBackend(), counts: counts),
            discoveryController: FakeDeviceAccessCoordinator()
        )
        let image = MTPItem(
            id: FakeMTPBackend.FixtureIDs.image1,
            kind: .file,
            size: nil
        )

        let first = await session.thumbnail(for: image)
        let second = await session.thumbnail(for: image)

        XCTAssertEqual(first, second)
        XCTAssertEqual(counts.count(for: image.id), 1)
    }
}
