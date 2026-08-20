import FileProvider
import Foundation
import UniformTypeIdentifiers
import XCTest

@MainActor
final class FileProviderAdapterTests: XCTestCase {
    func testRootStorageAndFileMetadataMapping() async throws {
        let root = FileProviderItem(rootDisplayName: "Pixel")
        XCTAssertEqual(root.itemIdentifier, .rootContainer)
        XCTAssertEqual(root.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(root.filename, "Pixel")
        XCTAssertEqual(root.contentType, .folder)
        XCTAssertTrue(root.capabilities.contains(.allowsContentEnumerating))
        XCTAssertNil(root.documentSize)

        let backend = FakeMTPBackend()
        let roots = try await backend.rootItems()
        let storageModel = try XCTUnwrap(roots.first)
        let storage = FileProviderItem(model: storageModel)
        XCTAssertEqual(
            storage.itemIdentifier.rawValue,
            FakeMTPBackend.FixtureIDs.internalStorage.fileProviderIdentifier
        )
        XCTAssertEqual(storage.parentItemIdentifier, .rootContainer)
        XCTAssertEqual(storage.filename, "Internal Storage")
        XCTAssertEqual(storage.contentType, .folder)
        XCTAssertTrue(storage.capabilities.contains(.allowsContentEnumerating))
        XCTAssertNil(storage.documentSize)

        let helloModel = try await backend.item(for: FakeMTPBackend.FixtureIDs.hello)
        let hello = FileProviderItem(model: helloModel)
        XCTAssertEqual(hello.itemIdentifier.rawValue, helloModel.id.fileProviderIdentifier)
        XCTAssertEqual(
            hello.parentItemIdentifier.rawValue,
            FakeMTPBackend.FixtureIDs.download.fileProviderIdentifier
        )
        XCTAssertEqual(hello.filename, "hello.txt")
        XCTAssertEqual(hello.contentType, .plainText)
        XCTAssertTrue(hello.capabilities.contains(.allowsReading))
        XCTAssertEqual(hello.documentSize?.uint64Value, helloModel.size)
        XCTAssertTrue(hello.isUploaded)

        let imageModel = try await backend.item(for: FakeMTPBackend.FixtureIDs.image1)
        let image = FileProviderItem(model: imageModel)
        XCTAssertEqual(image.contentType, .jpeg)
        XCTAssertEqual(image.documentSize?.uint64Value, imageModel.size)
        XCTAssertEqual(
            image.itemVersion.contentVersion as Data,
            FileProviderItem(model: imageModel).itemVersion.contentVersion as Data
        )
    }

    func testRepeatedRootEnumerationFinishesOnceWithStableUniqueIdentifiers() async {
        let enumerator = FileProviderEnumerator(
            containerIdentifier: .rootContainer,
            backend: FakeMTPBackend()
        )

        let first = await enumerate(enumerator, description: "first root enumeration")
        let second = await enumerate(enumerator, description: "second root enumeration")

        for snapshot in [first, second] {
            XCTAssertNil(snapshot.error)
            XCTAssertEqual(snapshot.finishCount, 1)
            XCTAssertNil(snapshot.nextPage)
            XCTAssertEqual(snapshot.items.count, 1)
            XCTAssertEqual(Set(snapshot.items.map(\.itemIdentifier)).count, snapshot.items.count)
        }

        XCTAssertEqual(
            first.items.map(\.itemIdentifier),
            second.items.map(\.itemIdentifier)
        )
        XCTAssertEqual(
            first.items.first?.itemIdentifier.rawValue,
            FakeMTPBackend.FixtureIDs.internalStorage.fileProviderIdentifier
        )
    }

    func testWorkingSetPublishesOnlyStorageRoots() async {
        // Publishing the whole tree makes fileproviderd ingest every item at
        // connect, which both delays interactive requests on a real device and
        // hides what folder browsing actually costs.
        let enumerator = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: FakeMTPBackend()
        )

        let snapshot = await enumerate(enumerator, description: "working set enumeration")
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.finishCount, 1)
        XCTAssertNil(snapshot.nextPage)
        XCTAssertEqual(
            snapshot.items.map(\.itemIdentifier),
            [providerIdentifier(FakeMTPBackend.FixtureIDs.internalStorage)]
        )
        XCTAssertEqual(snapshot.items.first?.parentItemIdentifier, .rootContainer)
    }

    func testInvalidIdentifierEnumerationFinishesWithNoSuchItem() async throws {
        let invalidIdentifier = NSFileProviderItemIdentifier("not-an-mtp-identifier")
        let enumerator = FileProviderEnumerator(
            containerIdentifier: invalidIdentifier,
            backend: FakeMTPBackend()
        )

        let snapshot = await enumerate(enumerator, description: "invalid identifier enumeration")
        XCTAssertEqual(snapshot.finishCount, 0)
        XCTAssertTrue(snapshot.items.isEmpty)

        let error = try XCTUnwrap(snapshot.error)
        let nsError = error as NSError
        XCTAssertEqual(nsError.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(nsError.code, NSFileProviderError.noSuchItem.rawValue)
    }

    func testLargeFolderReportsShortThenStreamsTheRestThroughTheWorkingSet() async throws {
        // Deliberately larger than any sensible first chunk so that the change
        // feed is exercised. The assertions describe the streaming contract
        // rather than specific chunk sizes, which are tuning decisions.
        let itemCount = 1_250
        let backend = LargeFolderBackend(itemCount: itemCount)
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: NSFileProviderItemIdentifier(
                backend.container.id.fileProviderIdentifier
            ),
            backend: backend,
            remainders: remainders
        )
        // A separate instance, as macOS creates it: the remainder queue is the
        // only thing the two share.
        let workingSet = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: backend,
            remainders: remainders
        )

        // Finder only paints a finished pass, so the first pass has to end even
        // though it is short.
        let first = await enumerate(folder, description: "first chunk")
        XCTAssertEqual(first.finishCount, 1)
        XCTAssertNil(first.nextPage)
        XCTAssertNil(first.error)
        XCTAssertGreaterThan(first.items.count, 0)
        XCTAssertLessThan(
            first.items.count,
            itemCount,
            "expected the first pass to report the folder short"
        )
        XCTAssertFalse(remainders.isEmpty, "the withheld items must be queued for the working set")

        var anchor = try await syncAnchor(of: workingSet)
        var batches: [ChangeSnapshot] = []

        while true {
            let batch = await enumerateChanges(
                workingSet,
                description: "change batch \(batches.count)",
                from: anchor
            )
            batches.append(batch)
            XCTAssertNil(batch.error)
            let next = try XCTUnwrap(batch.anchor)
            XCTAssertNotEqual(next, anchor, "the anchor must advance with each batch")
            anchor = next
            guard batch.moreComing else { break }
            XCTAssertLessThan(batches.count, 100, "change streaming did not terminate")
            if batches.count >= 100 { break }
        }

        XCTAssertGreaterThan(batches.count, 1, "expected the remainder to arrive in batches")
        XCTAssertTrue(batches.allSatisfy { $0.finishCount == 1 })
        XCTAssertTrue(remainders.isEmpty, "a fully streamed folder must be retired")

        // Every batch but the last carries a full load. Finder coalesces its
        // redraws, so a batch smaller than that window costs a round trip and
        // buys no repaint; the size is a tuning decision but evenness is not.
        let sizes = batches.dropLast().map(\.items.count)
        XCTAssertGreaterThan(sizes.count, 2, "expected several full batches")
        XCTAssertEqual(Set(sizes).count, 1, "batches must be evenly sized while a folder fills")
        XCTAssertLessThanOrEqual(
            try XCTUnwrap(batches.last?.items.count),
            try XCTUnwrap(sizes.first),
            "the last batch carries only what is left"
        )

        let identifiers = (first.items + batches.flatMap(\.items)).map(\.itemIdentifier)
        XCTAssertEqual(identifiers.count, itemCount)
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        XCTAssertEqual(
            identifiers.map(\.rawValue),
            backend.items.map { $0.id.fileProviderIdentifier },
            "the first chunk and the change batches must cover the folder in a stable order"
        )

        // Items arrive as working-set changes but have to land in the folder.
        let folderIdentifier = NSFileProviderItemIdentifier(
            backend.container.id.fileProviderIdentifier
        )
        XCTAssertTrue(
            batches.flatMap(\.items).allSatisfy { $0.parentItemIdentifier == folderIdentifier }
        )

        // Nothing is owed once the queue drains.
        let settled = await enumerateChanges(workingSet, description: "settled", from: anchor)
        XCTAssertTrue(settled.items.isEmpty)
        XCTAssertFalse(settled.moreComing)
    }

    func testSmallFolderEnumerationLeavesNothingOwed() async throws {
        let backend = LargeFolderBackend(itemCount: 3)
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: NSFileProviderItemIdentifier(
                backend.container.id.fileProviderIdentifier
            ),
            backend: backend,
            remainders: remainders
        )

        let snapshot = await enumerate(folder, description: "small folder")
        XCTAssertEqual(snapshot.items.count, 3)
        XCTAssertTrue(remainders.isEmpty)

        // A folder that fitted in one pass must not cost a second read; on a
        // real device that is a wasted USB round trip.
        let workingSet = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: backend,
            remainders: remainders
        )
        let batch = await enumerateChanges(
            workingSet,
            description: "small folder changes",
            from: try await syncAnchor(of: workingSet)
        )
        XCTAssertTrue(batch.items.isEmpty)
        XCTAssertFalse(batch.moreComing)
        XCTAssertEqual(backend.childrenPageCallCount, 1)
    }

    /// A storage root is this shape: too many items to be trivial, few enough
    /// that splitting it across a second commit is the whole delay a person
    /// sees. Twenty-five stands in for the 22 and 26 measured on a Pixel 6a.
    func testFolderTooSmallToStreamArrivesWholeInOnePass() async throws {
        let itemCount = 25
        let backend = LargeFolderBackend(itemCount: itemCount)
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: NSFileProviderItemIdentifier(
                backend.container.id.fileProviderIdentifier
            ),
            backend: backend,
            remainders: remainders
        )

        let snapshot = await enumerate(folder, description: "storage-root-sized folder")
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.items.count, itemCount)
        XCTAssertEqual(
            snapshot.items.map(\.itemIdentifier.rawValue),
            backend.items.map { $0.id.fileProviderIdentifier }
        )
        XCTAssertTrue(
            remainders.isEmpty,
            "a folder this size must not owe the working set a round trip"
        )
        XCTAssertEqual(backend.childrenPageCallCount, 1)
    }

    // MARK: - Serving a folder that has gone stale

    /// The trade this makes: a folder already read once paints from that read
    /// rather than waiting on the device, and the re-read arrives afterwards on
    /// the same channel a fill uses.
    func testAStaleFolderIsServedAtOnceAndReReadThroughTheWorkingSet() async throws {
        let backend = LargeFolderBackend(itemCount: 3, servesStale: true)
        let appeared = backend.container.id.appending("new.txt")
        let vanished = backend.items[0].id
        let stocked = LargeFolderBackend(
            itemCount: 3,
            servesStale: true,
            refreshResult: MTPListingChanges(
                changed: [
                    MTPItem(
                        id: appeared,
                        storageID: backend.container.storageID,
                        parentID: backend.container.id,
                        name: "new.txt",
                        kind: .file,
                        size: 1
                    )
                ],
                removed: [vanished]
            )
        )
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: providerIdentifier(stocked.container.id),
            backend: stocked,
            remainders: remainders
        )

        // Nothing is withheld — the folder fits — so the only thing owed is the
        // re-read, and the items are all there straight away.
        let snapshot = await enumerate(folder, description: "stale folder")
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.items.count, 3)
        XCTAssertEqual(stocked.refreshCallCount, 0, "the read must not happen on the way in")
        XCTAssertFalse(remainders.isEmpty, "a stale folder owes the device a re-read")

        let workingSet = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: stocked,
            remainders: remainders
        )
        let batch = await enumerateChanges(
            workingSet,
            description: "re-read",
            from: try await syncAnchor(of: workingSet)
        )

        XCTAssertNil(batch.error)
        XCTAssertEqual(stocked.refreshCallCount, 1)
        XCTAssertEqual(batch.items.map(\.itemIdentifier), [providerIdentifier(appeared)])
        XCTAssertEqual(batch.deleted, [providerIdentifier(vanished)])
        XCTAssertFalse(batch.moreComing)
        XCTAssertTrue(remainders.isEmpty, "a folder that has been re-read owes nothing")
    }

    func testAFolderThatIsStillFreshOwesNoReRead() async throws {
        let backend = LargeFolderBackend(itemCount: 3)
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: providerIdentifier(backend.container.id),
            backend: backend,
            remainders: remainders
        )

        _ = await enumerate(folder, description: "fresh folder")
        XCTAssertTrue(remainders.isEmpty)
        XCTAssertEqual(backend.refreshCallCount, 0)
    }

    /// A large folder can owe both at once. The items it was reported short by
    /// come first: they finish what Finder is already showing, where the re-read
    /// only corrects it.
    func testAFolderOwedBothIsFilledBeforeItIsReRead() async throws {
        let itemCount = 1_250
        let backend = LargeFolderBackend(itemCount: itemCount, servesStale: true)
        let remainders = FolderRemainderQueue()
        let folder = FileProviderEnumerator(
            containerIdentifier: providerIdentifier(backend.container.id),
            backend: backend,
            remainders: remainders
        )
        let workingSet = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: backend,
            remainders: remainders
        )

        let first = await enumerate(folder, description: "first chunk of a stale folder")
        XCTAssertLessThan(first.items.count, itemCount)

        var anchor = try await syncAnchor(of: workingSet)
        var delivered = first.items.count
        var refreshedAfter: Int?
        var rounds = 0

        while true {
            let before = backend.refreshCallCount
            let batch = await enumerateChanges(
                workingSet,
                description: "batch \(rounds)",
                from: anchor
            )
            XCTAssertNil(batch.error)
            if backend.refreshCallCount > before, refreshedAfter == nil {
                refreshedAfter = delivered
            }
            delivered += batch.items.count
            anchor = try XCTUnwrap(batch.anchor)
            rounds += 1
            guard batch.moreComing else { break }
            XCTAssertLessThan(rounds, 100, "the queue did not drain")
            if rounds >= 100 { break }
        }

        XCTAssertEqual(delivered, itemCount, "the fill has to cover the folder")
        XCTAssertEqual(
            refreshedAfter,
            itemCount,
            "the re-read must wait until the folder Finder is showing is complete"
        )
        XCTAssertEqual(backend.refreshCallCount, 1, "a re-read is owed once, not per batch")
        XCTAssertTrue(remainders.isEmpty)
    }

    func testUnreadableSyncAnchorExpires() async {
        let enumerator = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: LargeFolderBackend(itemCount: 3)
        )

        let batch = await enumerateChanges(
            enumerator,
            description: "stale anchor",
            from: NSFileProviderSyncAnchor(rawValue: Data("metadata-snapshot-v4".utf8))
        )
        let nsError = batch.error as NSError?
        XCTAssertEqual(nsError?.domain, NSFileProviderErrorDomain)
        XCTAssertEqual(nsError?.code, NSFileProviderError.syncAnchorExpired.rawValue)
    }

    func testAFolderThatCannotBeReadIsRetiredInsteadOfBlockingTheQueue() async throws {
        let remainders = FolderRemainderQueue()
        let unreadable = MTPItemID(storageID: 0x0001_0001).appending("Gone")
        remainders.arm(unreadable, resumeAt: 100)
        let workingSet = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: LargeFolderBackend(itemCount: 3),
            remainders: remainders
        )

        let batch = await enumerateChanges(
            workingSet,
            description: "unreadable folder",
            from: try await syncAnchor(of: workingSet)
        )
        XCTAssertNil(batch.error, "one bad folder must not fail the working set")
        XCTAssertTrue(batch.items.isEmpty)
        XCTAssertFalse(batch.moreComing)
        XCTAssertTrue(remainders.isEmpty)
    }

    private func syncAnchor(
        of enumerator: FileProviderEnumerator
    ) async throws -> NSFileProviderSyncAnchor {
        let anchor: NSFileProviderSyncAnchor? = await withCheckedContinuation { continuation in
            enumerator.currentSyncAnchor { continuation.resume(returning: $0) }
        }
        return try XCTUnwrap(anchor)
    }

    private func enumerateChanges(
        _ enumerator: FileProviderEnumerator,
        description: String,
        from anchor: NSFileProviderSyncAnchor
    ) async -> ChangeSnapshot {
        let completion = expectation(description: description)
        let observer = ChangeObserverSpy(completion: completion)

        enumerator.enumerateChanges(for: observer, from: anchor)
        await fulfillment(of: [completion], timeout: 2)
        return observer.snapshot
    }

    private func enumerate(
        _ enumerator: FileProviderEnumerator,
        description: String,
        startingAt page: NSFileProviderPage = NSFileProviderPage(
            rawValue: NSFileProviderPage.initialPageSortedByName as Data
        )
    ) async -> EnumerationSnapshot {
        let completion = expectation(description: description)
        let observer = EnumerationObserverSpy(completion: completion)

        enumerator.enumerateItems(for: observer, startingAt: page)
        await fulfillment(of: [completion], timeout: 2)
        return observer.snapshot
    }

    private func providerIdentifier(_ itemID: MTPItemID) -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(itemID.fileProviderIdentifier)
    }
}

private struct LargeFolderBackend: MTPBackend, Sendable {
    let container: MTPItem
    let items: [MTPItem]
    /// Whether the page that starts an enumeration says it owes a re-read, and
    /// what that re-read reports when the working set comes to collect it.
    let servesStale: Bool
    let refreshResult: MTPListingChanges
    private let childrenPageCalls = CallCounter()
    private let refreshCalls = CallCounter()

    var childrenPageCallCount: Int { childrenPageCalls.value }
    var refreshCallCount: Int { refreshCalls.value }

    init(
        itemCount: Int,
        servesStale: Bool = false,
        refreshResult: MTPListingChanges = .none
    ) {
        self.servesStale = servesStale
        self.refreshResult = refreshResult
        let storageID: UInt32 = 0x0001_0001
        let containerID = MTPItemID(storageID: storageID).appending("Large")
        container = MTPItem(
            id: containerID,
            storageID: storageID,
            parentID: MTPItemID(storageID: storageID),
            name: "Large",
            kind: .folder,
            size: nil
        )
        items = (0..<itemCount).map { index in
            MTPItem(
                id: containerID.appending(String(format: "file-%04d.txt", index)),
                storageID: storageID,
                parentID: containerID,
                name: String(format: "file-%04d.txt", index),
                kind: .file,
                size: UInt64(index)
            )
        }
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? {
        id == container.id ? container : items.first { $0.id == id }
    }

    func rootItems() async throws -> [MTPItem] { [] }
    func workingSetItems() async throws -> [MTPItem] { [container] + items }

    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        guard itemID == container.id else { throw MTPBackendError.itemNotFound(itemID) }
        return items
    }

    // Mirrors the protocol's default slicing so that reads can be counted; a
    // spurious read is the cost this design has to avoid on a real device.
    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage {
        childrenPageCalls.increment()
        guard itemID == container.id else { throw MTPBackendError.itemNotFound(itemID) }
        let safeOffset = min(max(0, offset), items.count)
        let end = min(items.count, safeOffset + max(1, limit))
        return MTPItemPage(
            items: Array(items[safeOffset..<end]),
            nextOffset: end < items.count ? end : nil,
            isStale: servesStale && offset == 0
        )
    }

    func refreshListing(of itemID: MTPItemID) async throws -> MTPListingChanges {
        refreshCalls.increment()
        guard itemID == container.id else { throw MTPBackendError.itemNotFound(itemID) }
        return refreshResult
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        guard let item = cachedItem(for: id) else { throw MTPBackendError.itemNotFound(id) }
        return item
    }

    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws {
        throw MTPBackendError.contentsUnavailable(id)
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private struct ChangeSnapshot {
    let items: [any NSFileProviderItem]
    let deleted: [NSFileProviderItemIdentifier]
    let finishCount: Int
    let anchor: NSFileProviderSyncAnchor?
    let moreComing: Bool
    let error: (any Error)?
}

private final class ChangeObserverSpy: NSObject, NSFileProviderChangeObserver,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let completion: XCTestExpectation
    private var recordedItems: [any NSFileProviderItem] = []
    private var recordedDeletions: [NSFileProviderItemIdentifier] = []
    private var recordedFinishCount = 0
    private var recordedAnchor: NSFileProviderSyncAnchor?
    private var recordedMoreComing = false
    private var recordedError: (any Error)?

    init(completion: XCTestExpectation) {
        self.completion = completion
        super.init()
    }

    func didUpdate(_ updatedItems: [any NSFileProviderItem]) {
        lock.lock()
        recordedItems.append(contentsOf: updatedItems)
        lock.unlock()
    }

    func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier]) {
        lock.lock()
        recordedDeletions.append(contentsOf: deletedItemIdentifiers)
        lock.unlock()
    }

    func finishEnumeratingChanges(
        upTo anchor: NSFileProviderSyncAnchor,
        moreComing: Bool
    ) {
        lock.lock()
        recordedFinishCount += 1
        recordedAnchor = anchor
        recordedMoreComing = moreComing
        let shouldFulfill = recordedFinishCount == 1
        lock.unlock()

        if shouldFulfill {
            completion.fulfill()
        }
    }

    func finishEnumeratingWithError(_ error: any Error) {
        lock.lock()
        recordedError = error
        lock.unlock()
        completion.fulfill()
    }

    var snapshot: ChangeSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ChangeSnapshot(
            items: recordedItems,
            deleted: recordedDeletions,
            finishCount: recordedFinishCount,
            anchor: recordedAnchor,
            moreComing: recordedMoreComing,
            error: recordedError
        )
    }
}

private struct EnumerationSnapshot {
    let items: [any NSFileProviderItem]
    let finishCount: Int
    let nextPage: NSFileProviderPage?
    let error: (any Error)?
}

private final class EnumerationObserverSpy: NSObject, NSFileProviderEnumerationObserver,
    @unchecked Sendable
{
    private let lock = NSLock()
    private let completion: XCTestExpectation
    private var recordedItems: [any NSFileProviderItem] = []
    private var recordedFinishCount = 0
    private var recordedNextPage: NSFileProviderPage?
    private var recordedError: (any Error)?

    init(completion: XCTestExpectation) {
        self.completion = completion
        super.init()
    }

    func didEnumerate(_ updatedItems: [any NSFileProviderItem]) {
        lock.lock()
        recordedItems.append(contentsOf: updatedItems)
        lock.unlock()
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        lock.lock()
        recordedFinishCount += 1
        recordedNextPage = nextPage
        let shouldFulfill = recordedFinishCount == 1
        lock.unlock()

        if shouldFulfill {
            completion.fulfill()
        }
    }

    func finishEnumeratingWithError(_ error: any Error) {
        lock.lock()
        recordedError = error
        lock.unlock()
        completion.fulfill()
    }

    var snapshot: EnumerationSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return EnumerationSnapshot(
            items: recordedItems,
            finishCount: recordedFinishCount,
            nextPage: recordedNextPage,
            error: recordedError
        )
    }
}
