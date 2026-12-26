import XCTest

final class ReadOnlyBackendTests: XCTestCase {
    func testFixtureHierarchyIsStable() async throws {
        let backend = FakeMTPBackend()
        let roots = try await backend.rootItems()
        let storage = try XCTUnwrap(roots.first)

        XCTAssertEqual(storage.id, FakeMTPBackend.FixtureIDs.internalStorage)
        let storageChildren = try await backend.directorySnapshot(of: storage.id)
        let cameraChildren = try await backend.directorySnapshot(
            of: FakeMTPBackend.FixtureIDs.camera
        )
        XCTAssertEqual(storageChildren.map(\.name), ["DCIM", "Download"])
        XCTAssertEqual(cameraChildren.map(\.name), ["IMG_0001.jpg", "IMG_0002.jpg"])
    }

    func testRangedReadsClampAtEOF() async throws {
        let backend = FakeMTPBackend()
        let id = FakeMTPBackend.FixtureIDs.hello
        let bytes = Data(FakeMTPBackend.helloText.utf8)

        let prefix = try await backend.readContents(of: id, offset: 0, length: 5)
        let tail = try await backend.readContents(
            of: id, offset: UInt64(bytes.count - 3), length: 100
        )
        let eof = try await backend.readContents(
            of: id, offset: UInt64(bytes.count), length: 100
        )
        let empty = try await backend.readContents(of: id, offset: 0, length: 0)
        XCTAssertEqual(prefix, Data(bytes.prefix(5)))
        XCTAssertEqual(tail, Data(bytes.suffix(3)))
        XCTAssertEqual(eof, Data())
        XCTAssertEqual(empty, Data())
    }

    func testDirectoryRequestReturnsTheFreshSnapshotAsOneGeneration() async throws {
        let backend = FakeMTPBackend()
        let folder = FakeMTPBackend.FixtureIDs.download
        let replacement = MTPItem(
            id: folder.appending("new.txt"),
            kind: .file,
            size: 3
        )
        backend.stageFreshSnapshot([replacement], for: folder)

        let snapshot = try await backend.directorySnapshot(of: folder)

        XCTAssertEqual(snapshot, [replacement])
        XCTAssertEqual(backend.snapshotRequestCount(for: folder), 1)
    }

    func testDirectoryContinuationUsesOneSnapshotAndStableOffsets() {
        let folder = FakeMTPBackend.FixtureIDs.camera
        let items = (0..<1_025).map { index in
            MTPItem(
                id: folder.appending(String(format: "IMG_%04d.jpg", index)),
                kind: .file,
                size: UInt64(index)
            )
        }

        var offset = 0
        var received: [MTPItem] = []
        while offset < items.count {
            let end = min(items.count, offset + 512)
            received.append(contentsOf: items[offset..<end])
            offset = end
        }

        XCTAssertEqual(received, items)
        XCTAssertEqual(Set(received.map(\.id)).count, items.count)
        XCTAssertEqual(MTPVolume.directoryIndex(cookie: 514, prefixCount: 2, childCount: 1_025), 514)
        XCTAssertNil(MTPVolume.directoryIndex(cookie: 1_028, prefixCount: 2, childCount: 1_025))
        XCTAssertEqual(MTPVolume.verifier(for: items), MTPVolume.verifier(for: items))
        XCTAssertNotEqual(MTPVolume.verifier(for: items), MTPVolume.verifier(for: Array(items.dropLast())))
    }

    func testACompleteFolderReadIsTheOnlyOneCalledComplete() {
        let coverage = MTPListingCoverage.of(
            undescribedCount: 0,
            describedCount: 12,
            reportedCount: 12,
            attemptedEveryHandle: true
        )

        XCTAssertEqual(coverage, .complete)
        XCTAssertTrue(coverage.isComplete)
        XCTAssertTrue(coverage.isEnumerable)
    }

    func testObjectsNoReadCanDescribeAreServedButNeverCalledComplete() {
        // Every handle was asked about, so the omission is known and bounded:
        // worth showing, and not a statement that the folder holds only these.
        let coverage = MTPListingCoverage.of(
            undescribedCount: 2,
            describedCount: 10,
            reportedCount: 12,
            attemptedEveryHandle: true
        )

        XCTAssertEqual(coverage, .undescribedObjects(2))
        XCTAssertTrue(coverage.isEnumerable)
        XCTAssertFalse(coverage.isComplete)
        // Not complete is what keeps such a generation out of the durable
        // snapshot and out of the freshness shortcut, so the next enumeration
        // goes back to the device rather than repeating this one.
        XCTAssertFalse(
            MTPDirectoryListing(items: [], handlesByName: [:], coverage: coverage).isComplete
        )
    }

    func testAnAbandonedFolderReadIsRefusedRatherThanShownAsTheFolder() {
        let coverage = MTPListingCoverage.of(
            undescribedCount: 1_900,
            describedCount: 100,
            reportedCount: 2_000,
            attemptedEveryHandle: false
        )

        XCTAssertEqual(coverage, .abandoned(described: 100, reported: 2_000))
        XCTAssertFalse(coverage.isEnumerable)
        XCTAssertFalse(coverage.isComplete)
    }

    func testAReadThatStoppedEarlyIsAbandonedEvenWithNothingLeftUndescribed() {
        // A read can stop on its last handle and have named everything it
        // asked about. It still never asked about the rest of the folder, so
        // its silence about them means nothing.
        let coverage = MTPListingCoverage.of(
            undescribedCount: 0,
            describedCount: 3,
            reportedCount: 900,
            attemptedEveryHandle: false
        )

        XCTAssertEqual(coverage, .abandoned(described: 3, reported: 900))
        XCTAssertFalse(coverage.isEnumerable)
    }

    // MARK: - Reusing a verified handle between ranged reads

    func testAVerifiedHandleIsReusedOnlyInsideAWindowThatUseDoesNotExtend() {
        let (cache, item) = cacheListingHello(handle: 27)
        let start = ContinuousClock.now
        XCTAssertNil(cache.verifiedHandle(for: item, now: start), "listing is not verification")

        cache.recordVerified(27, for: item, at: start)
        let nearlyExpired = start + MTPTuning.handleTrustWindow - .milliseconds(1)
        XCTAssertEqual(cache.verifiedHandle(for: item, now: nearlyExpired), 27)
        XCTAssertNil(cache.verifiedHandle(for: item, now: start + MTPTuning.handleTrustWindow))
    }

    func testRelistingToADifferentHandleEndsTrustInTheOldOne() {
        let (cache, item) = cacheListingHello(handle: 27)
        let start = ContinuousClock.now
        cache.recordVerified(27, for: item, at: start)

        cache.store(
            MTPDirectoryListing(items: [item], handlesByName: [item.name: 4804]),
            for: FakeMTPBackend.FixtureIDs.download
        )

        XCTAssertNil(cache.verifiedHandle(for: item, now: start))
    }

    func testAVerifiedHandleIsNotReusedOnceTheItemOrListingChanges() {
        let (cache, item) = cacheListingHello(handle: 27)
        let start = ContinuousClock.now
        cache.recordVerified(27, for: item, at: start)
        let resized = MTPItem(id: item.id, kind: .file, size: 21)
        XCTAssertNil(cache.verifiedHandle(for: resized, now: start))

        cache.remove(FakeMTPBackend.FixtureIDs.download)
        XCTAssertNil(cache.verifiedHandle(for: item, now: start))
    }

    func testForgettingAHandleForcesTheNextReadToVerify() {
        let (cache, item) = cacheListingHello(handle: 27)
        let start = ContinuousClock.now
        cache.recordVerified(27, for: item, at: start)
        cache.forgetVerifiedHandle(for: item.id)
        XCTAssertNil(cache.verifiedHandle(for: item, now: start))
    }

    private func cacheListingHello(handle: UInt32) -> (MTPFolderCache, MTPItem) {
        let item = MTPItem(id: FakeMTPBackend.FixtureIDs.hello, kind: .file, size: 20)
        let cache = MTPFolderCache()
        cache.store(
            MTPDirectoryListing(items: [item], handlesByName: [item.name: handle]),
            for: FakeMTPBackend.FixtureIDs.download
        )
        return (cache, item)
    }

    func testSemanticReadErrors() async throws {
        let backend = FakeMTPBackend()
        let missing = FakeMTPBackend.FixtureIDs.download.appending("missing.txt")

        await XCTAssertThrowsErrorAsync(
            try await backend.directorySnapshot(of: FakeMTPBackend.FixtureIDs.hello)
        ) { error in
            XCTAssertEqual(error as? MTPBackendError, .notAContainer(FakeMTPBackend.FixtureIDs.hello))
        }
        await XCTAssertThrowsErrorAsync(
            try await backend.readContents(of: missing, offset: 0, length: 1)
        ) { error in
            XCTAssertEqual(error as? MTPBackendError, .itemNotFound(missing))
        }
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ handler: (any Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw")
    } catch {
        handler(error)
    }
}
