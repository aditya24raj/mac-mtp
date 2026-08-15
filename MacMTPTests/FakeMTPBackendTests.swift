import ImageIO
import XCTest

@MainActor
final class FakeMTPBackendTests: XCTestCase {
    func testFakeDevicesHaveUniqueStableDomainIdentifiers() throws {
        let devices = FakeDeviceDescriptor.fixtures

        XCTAssertEqual(devices.map(\.displayName), ["Pixel", "Samsung Galaxy S24"])
        XCTAssertEqual(Set(devices.map(\.stableID)).count, devices.count)
        XCTAssertEqual(Set(devices.map(\.domainIdentifierRawValue)).count, devices.count)

        for device in devices {
            XCTAssertTrue(
                device.domainIdentifierRawValue.hasPrefix(
                    FakeDeviceDescriptor.domainIdentifierPrefix
                )
            )
            XCTAssertEqual(
                FakeDeviceDescriptor.matching(
                    domainIdentifierRawValue: device.domainIdentifierRawValue
                ),
                device
            )
        }
    }

    func testEachFakeDeviceProvidesIndependentContents() async throws {
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        var texts: [String] = []
        var imageData: [Data] = []

        for device in FakeDeviceDescriptor.fixtures {
            let backend = FakeMTPBackend(device: device)
            let deviceDirectory = temporaryDirectory.appendingPathComponent(device.stableID)
            let textURL = deviceDirectory.appendingPathComponent("hello.txt")
            let imageURL = deviceDirectory.appendingPathComponent("IMG_0001.jpg")

            try await backend.fetchContents(of: FakeMTPBackend.FixtureIDs.hello, to: textURL)
            try await backend.fetchContents(of: FakeMTPBackend.FixtureIDs.image1, to: imageURL)

            texts.append(String(decoding: try Data(contentsOf: textURL), as: UTF8.self))
            imageData.append(try Data(contentsOf: imageURL))
        }

        XCTAssertEqual(texts[0], "Hello from Pixel via mac-mtp.\n")
        XCTAssertEqual(texts[1], "Hello from Samsung Galaxy S24 via mac-mtp.\n")
        XCTAssertNotEqual(imageData[0], imageData[1])
    }

    func testHierarchyMatchesPixelFixture() async throws {
        let backend = FakeMTPBackend()

        let roots = try await backend.rootItems()
        let storage = try XCTUnwrap(roots.only)
        XCTAssertEqual(storage.id, FakeMTPBackend.FixtureIDs.internalStorage)
        XCTAssertEqual(storage.id.rawValue, "storage:00010001")
        XCTAssertEqual(storage.name, "Internal Storage")
        XCTAssertEqual(storage.kind, .storage)
        XCTAssertNil(storage.parentID)

        let storageChildren = try await backend.children(of: storage.id)
        XCTAssertEqual(storageChildren.map(\.name), ["DCIM", "Download"])

        let dcim = try XCTUnwrap(storageChildren.first { $0.name == "DCIM" })
        let dcimChildren = try await backend.children(of: dcim.id)
        let camera = try XCTUnwrap(dcimChildren.only)
        XCTAssertEqual(camera.name, "Camera")

        let cameraChildren = try await backend.children(of: camera.id)
        XCTAssertEqual(cameraChildren.map(\.name), ["IMG_0001.jpg", "IMG_0002.jpg"])

        let download = try XCTUnwrap(storageChildren.first { $0.name == "Download" })
        let downloadChildren = try await backend.children(of: download.id)
        let hello = try XCTUnwrap(downloadChildren.only)
        XCTAssertEqual(hello.name, "hello.txt")
        XCTAssertEqual(hello.parentID, download.id)
        XCTAssertEqual(hello.storageID, 0x0001_0001)
    }

    func testIdentifiersAreStableAndIndependentOfObjectHandles() throws {
        let identifiers = [
            FakeMTPBackend.FixtureIDs.internalStorage,
            FakeMTPBackend.FixtureIDs.dcim,
            FakeMTPBackend.FixtureIDs.camera,
            FakeMTPBackend.FixtureIDs.download,
            FakeMTPBackend.FixtureIDs.image1,
            FakeMTPBackend.FixtureIDs.image2,
            FakeMTPBackend.FixtureIDs.hello,
        ]

        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        for identifier in identifiers {
            XCTAssertEqual(MTPItemID(rawValue: identifier.rawValue), identifier)
            // Nothing device-assigned may appear in an identifier: this device
            // renumbers object handles and reuses them for other objects.
            XCTAssertFalse(identifier.rawValue.hasPrefix("object:"))
        }

        XCTAssertEqual(
            FakeMTPBackend.FixtureIDs.hello.rawValue,
            "path:00010001/Download/hello.txt"
        )
        XCTAssertEqual(FakeMTPBackend.FixtureIDs.hello.parent, FakeMTPBackend.FixtureIDs.download)
        XCTAssertEqual(FakeMTPBackend.FixtureIDs.internalStorage.parent, nil)

        // A filename may contain the escape character, so encoding round-trips.
        let awkward = FakeMTPBackend.FixtureIDs.camera.appending("100%_real/fake.jpg")
        XCTAssertEqual(MTPItemID(rawValue: awkward.rawValue), awkward)
        XCTAssertEqual(awkward.name, "100%_real/fake.jpg")

        XCTAssertNil(MTPItemID(rawValue: "/DCIM/Camera/IMG_0001.jpg"))
        XCTAssertNil(MTPItemID(rawValue: "path:not-hex/DCIM"))
        XCTAssertNil(MTPItemID(rawValue: "path:00010001"))
        XCTAssertNil(MTPItemID(rawValue: "object:0000002a"))
        XCTAssertNil(MTPItemID(fileProviderIdentifier: "storage:1"))
    }

    func testRepeatedEnumerationReturnsTheSameItemsWithoutDuplicates() async throws {
        let backend = FakeMTPBackend()

        let first = try await backend.children(of: FakeMTPBackend.FixtureIDs.internalStorage)
        let second = try await backend.children(of: FakeMTPBackend.FixtureIDs.internalStorage)

        XCTAssertEqual(first, second)
        XCTAssertEqual(Set(first.map(\.id)).count, first.count)
    }

    func testFreshBackendInstancesRecreateTheSameSnapshot() async throws {
        let firstBackend = FakeMTPBackend()
        let secondBackend = FakeMTPBackend()

        let firstRoots = try await firstBackend.rootItems()
        let secondRoots = try await secondBackend.rootItems()
        XCTAssertEqual(firstRoots, secondRoots)

        for containerID in [
            FakeMTPBackend.FixtureIDs.internalStorage,
            FakeMTPBackend.FixtureIDs.dcim,
            FakeMTPBackend.FixtureIDs.camera,
            FakeMTPBackend.FixtureIDs.download,
        ] {
            let firstChildren = try await firstBackend.children(of: containerID)
            let secondChildren = try await secondBackend.children(of: containerID)
            XCTAssertEqual(firstChildren, secondChildren)
        }
    }

    func testItemLookupReturnsCanonicalMetadata() async throws {
        let backend = FakeMTPBackend()
        let image = try await backend.item(for: FakeMTPBackend.FixtureIDs.image1)

        XCTAssertEqual(image.id.rawValue, "path:00010001/DCIM/Camera/IMG_0001.jpg")
        XCTAssertEqual(image.id.parent, FakeMTPBackend.FixtureIDs.camera)
        XCTAssertEqual(image.id.name, "IMG_0001.jpg")
        XCTAssertEqual(image.kind, .file)
        XCTAssertNotNil(image.size)
    }

    func testHelloTextCanBeFetched() async throws {
        let backend = FakeMTPBackend()
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let destination = temporaryDirectory.appendingPathComponent("hello.txt")
        try await backend.fetchContents(of: FakeMTPBackend.FixtureIDs.hello, to: destination)

        let data = try Data(contentsOf: destination)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), FakeMTPBackend.helloText)
        let item = try await backend.item(for: FakeMTPBackend.FixtureIDs.hello)
        XCTAssertEqual(item.size, UInt64(data.count))
    }

    func testFetchReportsTransferredBytes() async throws {
        let backend = FakeMTPBackend()
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let recorder = TransferRecorder()
        let progress = MTPTransferProgress { sent, total in
            recorder.record(sent: sent, total: total)
        }
        let destination = temporaryDirectory.appendingPathComponent("hello.txt")
        try await backend.fetchContents(
            of: FakeMTPBackend.FixtureIDs.hello,
            to: destination,
            progress: progress
        )

        let item = try await backend.item(for: FakeMTPBackend.FixtureIDs.hello)
        let updates = recorder.updates
        XCTAssertFalse(updates.isEmpty)
        XCTAssertEqual(updates.last?.sent, item.size)
        XCTAssertEqual(updates.last?.total, item.size)
        XCTAssertFalse(progress.isCancelled)
    }

    func testThumbnailsAreServedWithoutMaterializingContents() async throws {
        let backend = FakeMTPBackend()

        let imageThumbnail = try await backend.thumbnail(for: FakeMTPBackend.FixtureIDs.image1)
        XCTAssertEqual(try XCTUnwrap(imageThumbnail).prefix(2), Data([0xff, 0xd8]))

        // Items without a preview must report nil rather than fall back to a
        // full download, which is what made large folders hang.
        let textThumbnail = try await backend.thumbnail(for: FakeMTPBackend.FixtureIDs.hello)
        XCTAssertNil(textThumbnail)
        let folderThumbnail = try await backend.thumbnail(for: FakeMTPBackend.FixtureIDs.download)
        XCTAssertNil(folderThumbnail)
    }

    func testCancellingATransferIsVisibleToTheBackend() throws {
        // A libmtp download runs inside one blocking C call, so this flag is the
        // only channel a cancelled File Provider request has into the transfer.
        let progress = MTPTransferProgress()
        XCTAssertFalse(progress.isCancelled)

        progress.cancel()

        XCTAssertTrue(progress.isCancelled)
    }

    func testGeneratedJPEGsCanBeDecoded() async throws {
        let backend = FakeMTPBackend()
        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        var fetchedData: [Data] = []
        for (index, identifier) in [
            FakeMTPBackend.FixtureIDs.image1,
            FakeMTPBackend.FixtureIDs.image2,
        ].enumerated() {
            let destination = temporaryDirectory.appendingPathComponent("image-\(index).jpg")
            try await backend.fetchContents(of: identifier, to: destination)

            let data = try Data(contentsOf: destination)
            fetchedData.append(data)
            XCTAssertEqual(data.prefix(2), Data([0xff, 0xd8]))

            let source = try XCTUnwrap(CGImageSourceCreateWithURL(destination as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetCount(source), 1)
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil))

            let item = try await backend.item(for: identifier)
            XCTAssertEqual(item.size, UInt64(data.count))
        }

        XCTAssertNotEqual(fetchedData[0], fetchedData[1])
    }

    func testSemanticErrorsAreReported() async throws {
        let backend = FakeMTPBackend()
        let unknown = FakeMTPBackend.FixtureIDs.camera.appending("missing.jpg")

        do {
            _ = try await backend.item(for: unknown)
            XCTFail("Expected item lookup to fail")
        } catch let error as MTPBackendError {
            XCTAssertEqual(error, .itemNotFound(unknown))
        }

        do {
            _ = try await backend.children(of: FakeMTPBackend.FixtureIDs.hello)
            XCTFail("Expected file enumeration to fail")
        } catch let error as MTPBackendError {
            XCTAssertEqual(error, .notAContainer(FakeMTPBackend.FixtureIDs.hello))
        }

        let temporaryDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }
        do {
            try await backend.fetchContents(
                of: FakeMTPBackend.FixtureIDs.download,
                to: temporaryDirectory.appendingPathComponent("folder")
            )
            XCTFail("Expected folder content fetch to fail")
        } catch let error as MTPBackendError {
            XCTAssertEqual(error, .contentsUnavailable(FakeMTPBackend.FixtureIDs.download))
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FakeMTPBackendTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private extension Collection {
    var only: Element? {
        count == 1 ? first : nil
    }
}

private final class TransferRecorder: @unchecked Sendable {
    struct Update: Equatable {
        let sent: UInt64
        let total: UInt64
    }

    private let lock = NSLock()
    private var recorded: [Update] = []

    var updates: [Update] {
        lock.withLock { recorded }
    }

    func record(sent: UInt64, total: UInt64) {
        lock.withLock { recorded.append(Update(sent: sent, total: total)) }
    }
}
