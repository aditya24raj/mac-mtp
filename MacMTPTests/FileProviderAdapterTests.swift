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

    func testWorkingSetEnumeratesFullUniqueTreeWithCorrectParents() async {
        let enumerator = FileProviderEnumerator(
            containerIdentifier: .workingSet,
            backend: FakeMTPBackend()
        )

        let snapshot = await enumerate(enumerator, description: "working set enumeration")
        XCTAssertNil(snapshot.error)
        XCTAssertEqual(snapshot.finishCount, 1)
        XCTAssertNil(snapshot.nextPage)
        XCTAssertEqual(snapshot.items.count, 7)
        XCTAssertEqual(Set(snapshot.items.map(\.itemIdentifier)).count, 7)

        let itemsByIdentifier = Dictionary(
            uniqueKeysWithValues: snapshot.items.map { ($0.itemIdentifier, $0) }
        )
        let expectedParents: [MTPItemID: NSFileProviderItemIdentifier] = [
            FakeMTPBackend.FixtureIDs.internalStorage: .rootContainer,
            FakeMTPBackend.FixtureIDs.dcim: providerIdentifier(FakeMTPBackend.FixtureIDs.internalStorage),
            FakeMTPBackend.FixtureIDs.download: providerIdentifier(FakeMTPBackend.FixtureIDs.internalStorage),
            FakeMTPBackend.FixtureIDs.camera: providerIdentifier(FakeMTPBackend.FixtureIDs.dcim),
            FakeMTPBackend.FixtureIDs.image1: providerIdentifier(FakeMTPBackend.FixtureIDs.camera),
            FakeMTPBackend.FixtureIDs.image2: providerIdentifier(FakeMTPBackend.FixtureIDs.camera),
            FakeMTPBackend.FixtureIDs.hello: providerIdentifier(FakeMTPBackend.FixtureIDs.download),
        ]

        for (itemID, expectedParent) in expectedParents {
            guard let item = itemsByIdentifier[providerIdentifier(itemID)] else {
                XCTFail("Missing working-set item \(itemID.fileProviderIdentifier)")
                continue
            }
            XCTAssertEqual(item.parentItemIdentifier, expectedParent)
        }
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

    func testLargeFolderEnumerationReturnsBoundedStablePages() async throws {
        // Deliberately larger than any sensible page size so that continuation
        // is exercised. The assertions describe the paging contract rather than
        // a specific page size, which is a tuning decision.
        let itemCount = 1_250
        let backend = LargeFolderBackend(itemCount: itemCount)
        let enumerator = FileProviderEnumerator(
            containerIdentifier: NSFileProviderItemIdentifier(
                backend.container.id.fileProviderIdentifier
            ),
            backend: backend
        )

        var page: NSFileProviderPage? = NSFileProviderPage(
            rawValue: NSFileProviderPage.initialPageSortedByName as Data
        )
        var snapshots: [EnumerationSnapshot] = []

        while let currentPage = page {
            let snapshot = await enumerate(
                enumerator,
                description: "large folder page \(snapshots.count)",
                startingAt: currentPage
            )
            snapshots.append(snapshot)
            page = snapshot.nextPage
            // Guards against a page token that never advances.
            XCTAssertLessThan(snapshots.count, 100, "enumeration did not terminate")
            if snapshots.count >= 100 { break }
        }

        XCTAssertGreaterThan(snapshots.count, 1, "expected the folder to be paged")
        XCTAssertNil(snapshots.last?.nextPage)
        XCTAssertTrue(snapshots.allSatisfy { $0.finishCount == 1 && $0.error == nil })

        // Every page but the last is full, and none exceeds that size.
        let pageSize = try XCTUnwrap(snapshots.first?.items.count)
        XCTAssertTrue(snapshots.dropLast().allSatisfy { $0.items.count == pageSize })
        XCTAssertTrue(snapshots.allSatisfy { $0.items.count <= pageSize })

        let identifiers = snapshots.flatMap { $0.items.map(\.itemIdentifier) }
        XCTAssertEqual(identifiers.count, itemCount)
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        XCTAssertEqual(
            identifiers.map(\.rawValue),
            backend.items.map { $0.id.fileProviderIdentifier },
            "pages must cover the folder in a stable order"
        )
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

    init(itemCount: Int) {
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
