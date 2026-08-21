import FileProvider
import Foundation
import UniformTypeIdentifiers
import XCTest

/// The write path, exercised against the fixture device.
///
/// Every one of these is a claim about identity as much as about bytes. This
/// provider's identifier is the path, so a create has to prove the new
/// identifier resolves, a delete has to prove the old one stops resolving, and
/// a rename — which is where a path-shaped identity is under the most strain —
/// has to prove the whole subtree moved with it.
@MainActor
final class WritePathTests: XCTestCase {

    // MARK: - Delete

    func testDeletingAFileRemovesItFromItsFolderAndFromLookup() async throws {
        let backend = FakeMTPBackend()
        let hello = FakeMTPBackend.FixtureIDs.hello

        try await backend.deleteItem(hello)

        await XCTAssertThrowsBackendError(.itemNotFound(hello)) {
            try await backend.item(for: hello)
        }
        let remaining = try await backend.children(of: FakeMTPBackend.FixtureIDs.download)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertNil(backend.cachedItem(for: hello))
    }

    func testDeletingAFolderTakesEverythingBelowItWithIt() async throws {
        let backend = FakeMTPBackend()
        let dcim = FakeMTPBackend.FixtureIDs.dcim

        try await backend.deleteItem(dcim)

        for id in [dcim, FakeMTPBackend.FixtureIDs.camera, FakeMTPBackend.FixtureIDs.image1] {
            await XCTAssertThrowsBackendError(.itemNotFound(id)) {
                try await backend.item(for: id)
            }
        }
        let storageChildren = try await backend.children(
            of: FakeMTPBackend.FixtureIDs.internalStorage
        )
        XCTAssertEqual(storageChildren.map(\.name), ["Download"])
    }

    /// File Provider only sets the recursive flag when it means it. A folder
    /// that still has items in it and no flag is a call this provider must
    /// refuse rather than widen on its own.
    func testANonEmptyFolderIsNotDeletedWithoutTheRecursiveFlag() async throws {
        let backend = FakeMTPBackend()
        let dcim = FakeMTPBackend.FixtureIDs.dcim

        await XCTAssertThrowsBackendError(.containerNotEmpty(dcim)) {
            try await backend.deleteItem(dcim, recursive: false)
        }
        XCTAssertNotNil(backend.cachedItem(for: FakeMTPBackend.FixtureIDs.image1))
    }

    func testAnEmptyFolderGoesWithoutTheRecursiveFlag() async throws {
        let backend = FakeMTPBackend()
        let empty = try await backend.createFolder(
            named: "Empty",
            in: FakeMTPBackend.FixtureIDs.internalStorage
        )

        try await backend.deleteItem(empty.id, recursive: false)

        await XCTAssertThrowsBackendError(.itemNotFound(empty.id)) {
            try await backend.item(for: empty.id)
        }
    }

    func testAStorageCannotBeDeleted() async throws {
        let backend = FakeMTPBackend()
        let storage = FakeMTPBackend.FixtureIDs.internalStorage

        await XCTAssertThrowsBackendError(.writeUnsupported("deleting a storage")) {
            try await backend.deleteItem(storage)
        }
        XCTAssertNotNil(backend.cachedItem(for: storage))
    }

    func testDeletingSomethingAlreadyGoneIsReportedAsMissing() async throws {
        let backend = FakeMTPBackend()
        let absent = FakeMTPBackend.FixtureIDs.download.appending("never-existed.txt")

        await XCTAssertThrowsBackendError(.itemNotFound(absent)) {
            try await backend.deleteItem(absent)
        }
    }

    // MARK: - Create

    func testACreatedFolderIsImmediatelyBrowsable() async throws {
        let backend = FakeMTPBackend()
        let parent = FakeMTPBackend.FixtureIDs.internalStorage

        let created = try await backend.createFolder(named: "Notes", in: parent)

        XCTAssertEqual(created.id, parent.appending("Notes"))
        XCTAssertEqual(created.kind, .folder)
        XCTAssertEqual(created.parentID, parent)
        XCTAssertNil(created.size)
        let children = try await backend.children(of: parent)
        XCTAssertTrue(children.contains { $0.id == created.id })
        let lookedUp = try await backend.item(for: created.id)
        XCTAssertEqual(lookedUp, created)
    }

    func testAnUploadedFileKeepsItsBytesAndItsSize() async throws {
        let backend = FakeMTPBackend()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("upload-source")
        let payload = Data("a written object\n".utf8)
        try payload.write(to: source)

        let created = try await backend.createFile(
            named: "notes.txt",
            in: FakeMTPBackend.FixtureIDs.download,
            from: source,
            progress: nil
        )

        XCTAssertEqual(created.kind, .file)
        XCTAssertEqual(created.size, UInt64(payload.count))
        let readBack = directory.appendingPathComponent("read-back")
        try await backend.fetchContents(of: created.id, to: readBack)
        XCTAssertEqual(try Data(contentsOf: readBack), payload)
    }

    func testAnUploadReportsItsBytesToTheProgressItWasGiven() async throws {
        let backend = FakeMTPBackend()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("upload-source")
        let payload = Data(repeating: 0x2A, count: 4_096)
        try payload.write(to: source)

        let reported = Reported()
        let progress = MTPTransferProgress { sent, total in
            reported.record(sent: sent, total: total)
        }
        _ = try await backend.createFile(
            named: "blob.bin",
            in: FakeMTPBackend.FixtureIDs.download,
            from: source,
            progress: progress
        )

        XCTAssertEqual(reported.last?.sent, UInt64(payload.count))
        XCTAssertEqual(reported.last?.total, UInt64(payload.count))
    }

    /// MTP itself is happy to keep two objects with one name in one folder.
    /// This provider cannot: both would claim the same identifier. The check
    /// belongs in the backend rather than in the extension because it is a
    /// constraint of the identity model, not of Finder.
    func testCreatingOverAnExistingNameIsRejectedRatherThanDuplicated() async throws {
        let backend = FakeMTPBackend()
        let download = FakeMTPBackend.FixtureIDs.download

        await XCTAssertThrowsBackendError(.nameInUse(FakeMTPBackend.FixtureIDs.hello)) {
            _ = try await backend.createFolder(named: "hello.txt", in: download)
        }
        let children = try await backend.children(of: download)
        XCTAssertEqual(children.count, 1)
        XCTAssertEqual(children.first?.kind, .file)
    }

    func testAFileCannotBeCreatedInsideAFile() async throws {
        let backend = FakeMTPBackend()
        let hello = FakeMTPBackend.FixtureIDs.hello

        await XCTAssertThrowsBackendError(.notAContainer(hello)) {
            _ = try await backend.createFolder(named: "nested", in: hello)
        }
    }

    // MARK: - Rename and move

    func testRenamingAFileChangesItsIdentifierAndRetiresTheOldOne() async throws {
        let backend = FakeMTPBackend()
        let download = FakeMTPBackend.FixtureIDs.download
        let original = FakeMTPBackend.FixtureIDs.hello

        let renamed = try await backend.moveItem(
            original,
            toParent: download,
            named: "greeting.txt"
        )

        XCTAssertEqual(renamed.id, download.appending("greeting.txt"))
        XCTAssertEqual(renamed.name, "greeting.txt")
        XCTAssertNotEqual(renamed.id, original)
        await XCTAssertThrowsBackendError(.itemNotFound(original)) {
            try await backend.item(for: original)
        }
        let children = try await backend.children(of: download)
        XCTAssertEqual(children.map(\.name), ["greeting.txt"])
    }

    func testARenamedFileKeepsItsContents() async throws {
        let backend = FakeMTPBackend()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let renamed = try await backend.moveItem(
            FakeMTPBackend.FixtureIDs.hello,
            toParent: FakeMTPBackend.FixtureIDs.download,
            named: "greeting.txt"
        )

        let destination = directory.appendingPathComponent("greeting.txt")
        try await backend.fetchContents(of: renamed.id, to: destination)
        XCTAssertEqual(
            String(decoding: try Data(contentsOf: destination), as: UTF8.self),
            FakeMTPBackend.helloText
        )
    }

    func testMovingAFolderRewritesEveryIdentifierBelowIt() async throws {
        let backend = FakeMTPBackend()
        let camera = FakeMTPBackend.FixtureIDs.camera
        let download = FakeMTPBackend.FixtureIDs.download

        let moved = try await backend.moveItem(camera, toParent: download, named: "Camera")

        XCTAssertEqual(moved.id, download.appending("Camera"))
        let movedImage = download.appending("Camera").appending("IMG_0001.jpg")
        let image = try await backend.item(for: movedImage)
        XCTAssertEqual(image.parentID, moved.id)
        await XCTAssertThrowsBackendError(.itemNotFound(FakeMTPBackend.FixtureIDs.image1)) {
            try await backend.item(for: FakeMTPBackend.FixtureIDs.image1)
        }
        let dcimChildren = try await backend.children(of: FakeMTPBackend.FixtureIDs.dcim)
        XCTAssertTrue(dcimChildren.isEmpty)
        let movedChildren = try await backend.children(of: moved.id)
        XCTAssertEqual(movedChildren.map(\.name), ["IMG_0001.jpg", "IMG_0002.jpg"])
    }

    func testAFolderCannotBeMovedInsideItself() async throws {
        let backend = FakeMTPBackend()
        let dcim = FakeMTPBackend.FixtureIDs.dcim

        do {
            _ = try await backend.moveItem(
                dcim,
                toParent: FakeMTPBackend.FixtureIDs.camera,
                named: "DCIM"
            )
            XCTFail("moving a folder into its own subtree must be refused")
        } catch let error as MTPBackendError {
            guard case .operationFailed = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertNotNil(backend.cachedItem(for: FakeMTPBackend.FixtureIDs.image1))
    }

    func testMovingOntoATakenNameIsRejected() async throws {
        let backend = FakeMTPBackend()

        await XCTAssertThrowsBackendError(.nameInUse(FakeMTPBackend.FixtureIDs.image2)) {
            _ = try await backend.moveItem(
                FakeMTPBackend.FixtureIDs.image1,
                toParent: FakeMTPBackend.FixtureIDs.camera,
                named: "IMG_0002.jpg"
            )
        }
        XCTAssertNotNil(backend.cachedItem(for: FakeMTPBackend.FixtureIDs.image1))
    }

    func testMovingAnItemNowhereIsANoOp() async throws {
        let backend = FakeMTPBackend()
        let hello = FakeMTPBackend.FixtureIDs.hello

        let unchanged = try await backend.moveItem(
            hello,
            toParent: FakeMTPBackend.FixtureIDs.download,
            named: "hello.txt"
        )

        XCTAssertEqual(unchanged.id, hello)
    }

    // MARK: - Replace contents

    func testReplacingContentsKeepsTheIdentifierAndSwapsTheBytes() async throws {
        let backend = FakeMTPBackend()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("new-contents")
        let payload = Data("edited on the mac\n".utf8)
        try payload.write(to: source)
        let hello = FakeMTPBackend.FixtureIDs.hello

        let replaced = try await backend.replaceContents(of: hello, from: source, progress: nil)

        XCTAssertEqual(replaced.id, hello, "an edit must not move the item")
        XCTAssertEqual(replaced.size, UInt64(payload.count))
        let readBack = directory.appendingPathComponent("read-back")
        try await backend.fetchContents(of: hello, to: readBack)
        XCTAssertEqual(try Data(contentsOf: readBack), payload)
        let downloadChildren = try await backend.children(of: FakeMTPBackend.FixtureIDs.download)
        XCTAssertEqual(downloadChildren.count, 1, "an edit must not leave a temporary object behind")
    }

    func testAFolderHasNoContentsToReplace() async throws {
        let backend = FakeMTPBackend()
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("payload")
        try Data("x".utf8).write(to: source)
        let camera = FakeMTPBackend.FixtureIDs.camera

        await XCTAssertThrowsBackendError(.contentsUnavailable(camera)) {
            _ = try await backend.replaceContents(of: camera, from: source, progress: nil)
        }
    }

    // MARK: - A backend that does not write

    func testAReadOnlyBackendReportsWritesAsUnsupportedRatherThanFailed() async throws {
        let backend = EmptyMTPBackend()
        let id = MTPItemID(storageID: 1).appending("anything")

        await XCTAssertThrowsBackendError(.writeUnsupported("deleting items")) {
            try await backend.deleteItem(id)
        }
        await XCTAssertThrowsBackendError(.writeUnsupported("creating folders")) {
            _ = try await backend.createFolder(named: "x", in: MTPItemID(storageID: 1))
        }
    }

    /// A phone that is locked or busy is a transient problem, and macOS retries
    /// those. Reporting it as "this provider does not support writing" would
    /// stop it asking again for the life of the domain.
    func testAnUnavailableDeviceReportsWritesAsADeviceProblem() async throws {
        let backend = UnavailableMTPBackend(detail: "The phone is locked.")

        await XCTAssertThrowsBackendError(.deviceUnavailable("The phone is locked.")) {
            try await backend.deleteItem(MTPItemID(storageID: 1).appending("anything"))
        }
    }

    // MARK: - Capabilities

    /// Note that `allowsAddingSubItems` and `allowsWriting` are one bit, as are
    /// `allowsContentEnumerating` and `allowsReading`: FileProvider reads the
    /// same two bits differently depending on whether the item is a container.
    /// So these assert the bits, and the names are only how each kind reads
    /// them.
    func testCapabilitiesMatchWhatMTPCanActuallyDoToEachKind() async throws {
        let backend = FakeMTPBackend()

        let root = FileProviderItem(rootDisplayName: "Pixel")
        // Storages are hardware. Nothing may be created beside one.
        XCTAssertFalse(root.capabilities.contains(.allowsAddingSubItems))
        XCTAssertFalse(root.capabilities.contains(.allowsDeleting))

        let storage = FileProviderItem(
            model: try await backend.item(for: FakeMTPBackend.FixtureIDs.internalStorage)
        )
        XCTAssertTrue(storage.capabilities.contains(.allowsAddingSubItems))
        XCTAssertFalse(storage.capabilities.contains(.allowsRenaming))
        XCTAssertFalse(storage.capabilities.contains(.allowsReparenting))
        XCTAssertFalse(storage.capabilities.contains(.allowsDeleting))

        let folder = FileProviderItem(
            model: try await backend.item(for: FakeMTPBackend.FixtureIDs.camera)
        )
        for capability in [
            NSFileProviderItemCapabilities.allowsAddingSubItems,
            .allowsRenaming,
            .allowsReparenting,
            .allowsDeleting,
            .allowsContentEnumerating,
        ] {
            XCTAssertTrue(folder.capabilities.contains(capability))
        }

        let file = FileProviderItem(
            model: try await backend.item(for: FakeMTPBackend.FixtureIDs.hello)
        )
        for capability in [
            NSFileProviderItemCapabilities.allowsReading,
            .allowsWriting,
            .allowsRenaming,
            .allowsReparenting,
            .allowsDeleting,
        ] {
            XCTAssertTrue(file.capabilities.contains(capability))
        }
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-mtp-write-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func XCTAssertThrowsBackendError(
        _ expected: MTPBackendError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as MTPBackendError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("expected \(expected), got \(error)", file: file, line: line)
        }
    }
}

/// Collects progress callbacks from whichever thread reports them.
private final class Reported: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(sent: UInt64, total: UInt64)] = []

    var last: (sent: UInt64, total: UInt64)? {
        lock.withLock { samples.last }
    }

    func record(sent: UInt64, total: UInt64) {
        lock.withLock { samples.append((sent, total)) }
    }
}
