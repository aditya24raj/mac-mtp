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

    private func enumerate(
        _ enumerator: FileProviderEnumerator,
        description: String
    ) async -> EnumerationSnapshot {
        let completion = expectation(description: description)
        let observer = EnumerationObserverSpy(completion: completion)
        let initialPage = NSFileProviderPage(
            rawValue: NSFileProviderPage.initialPageSortedByName as Data
        )

        enumerator.enumerateItems(for: observer, startingAt: initialPage)
        await fulfillment(of: [completion], timeout: 2)
        return observer.snapshot
    }

    private func providerIdentifier(_ itemID: MTPItemID) -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(itemID.fileProviderIdentifier)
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
