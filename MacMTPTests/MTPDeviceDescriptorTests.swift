import XCTest

final class MTPDeviceDescriptorTests: XCTestCase {
    func testSerialProducesStablePrivacyPreservingIdentity() {
        let first = MTPDeviceDescriptor.makeStableID(
            serialNumber: "  ABC123  ",
            vendorID: 0x18d1,
            productID: 0x4ee1,
            busLocation: 0x0010_0000
        )
        let second = MTPDeviceDescriptor.makeStableID(
            serialNumber: "abc123",
            vendorID: 0xffff,
            productID: 0xffff,
            busLocation: 0xffff_ffff
        )

        XCTAssertEqual(first, second)
        XCTAssertTrue(first.hasPrefix("mtp-"))
        XCTAssertFalse(first.contains("abc123"))
    }

    func testUSBLocationIsFallbackWhenSerialIsUnavailable() {
        let first = MTPDeviceDescriptor.makeStableID(
            serialNumber: nil,
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 0x0010_0000
        )
        let same = MTPDeviceDescriptor.makeStableID(
            serialNumber: " ",
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 0x0010_0000
        )
        let differentPort = MTPDeviceDescriptor.makeStableID(
            serialNumber: nil,
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 0x0020_0000
        )

        XCTAssertEqual(first, same)
        XCTAssertNotEqual(first, differentPort)
    }

    func testDisplayNameFallsBackFromModelToManufacturer() {
        let descriptor = MTPDeviceDescriptor(
            stableID: "mtp-test",
            manufacturer: "Samsung",
            model: " ",
            serialNumber: nil,
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 1,
            deviceNumber: 2,
            storages: [],
            availability: .unavailable,
            statusDetail: nil
        )

        XCTAssertEqual(descriptor.displayName, "Samsung")
    }

    func testDomainIdentifierIsStableAndRecognizable() {
        let descriptor = makeDescriptor()

        XCTAssertEqual(
            descriptor.domainIdentifierRawValue,
            "dev.mac-mtp.device.mtp-0123456789abcdef"
        )
        XCTAssertTrue(
            MTPDeviceDescriptor.matches(
                domainIdentifierRawValue: descriptor.domainIdentifierRawValue
            )
        )
        XCTAssertFalse(
            MTPDeviceDescriptor.matches(
                domainIdentifierRawValue: "dev.mac-mtp.device.fake-pixel-001"
            )
        )
    }

    func testDescriptorRoundTripsThroughFileProviderDomainUserInfo() throws {
        let descriptor = makeDescriptor()

        let decoded = try MTPDeviceDescriptor.fromDomainUserInfo(
            descriptor.domainUserInfo
        )

        XCTAssertEqual(decoded, descriptor)
    }

    func testMissingFileProviderDomainUserInfoDoesNotInventADevice() throws {
        XCTAssertNil(try MTPDeviceDescriptor.fromDomainUserInfo(nil))
        XCTAssertNil(try MTPDeviceDescriptor.fromDomainUserInfo(["other": Data()]))
    }

    func testRegistryRoundTripsDeviceAndResolvesDomain() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let descriptor = makeDescriptor()
        try registry.saveDevices([descriptor])

        XCTAssertEqual(try registry.loadDevices(), [descriptor])
        XCTAssertEqual(
            try registry.device(forDomainIdentifier: descriptor.domainIdentifierRawValue),
            descriptor
        )
        XCTAssertNil(
            try registry.device(forDomainIdentifier: "dev.mac-mtp.device.mtp-missing")
        )
        // Versioned so snapshots written when items were identified by MTP
        // object handle are discarded rather than read back as paths.
        XCTAssertEqual(
            registry.metadataSnapshotURL(for: descriptor).lastPathComponent,
            descriptor.stableID + "-v3.json"
        )
    }

    func testStableIDRoundTripsThroughTheDomainIdentifier() {
        let descriptor = makeDescriptor()
        XCTAssertEqual(
            MTPDeviceDescriptor.stableID(
                forDomainIdentifierRawValue: descriptor.domainIdentifierRawValue
            ),
            descriptor.stableID
        )
        // An identifier belonging to some other provider names nothing here,
        // and must not be turned into a path this app would then delete.
        XCTAssertNil(
            MTPDeviceDescriptor.stableID(forDomainIdentifierRawValue: "com.example.other")
        )
    }

    func testRemovingOneDeviceSnapshotLeavesTheOthers() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)

        let goneURL = registry.metadataSnapshotURL(forStableID: "mtp-gone")
        let stayURL = registry.metadataSnapshotURL(forStableID: "mtp-stay")
        try FileManager.default.createDirectory(
            at: goneURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("[]".utf8).write(to: goneURL)
        try Data("[]".utf8).write(to: stayURL)

        try registry.removeMetadata(forStableID: "mtp-gone")

        XCTAssertFalse(FileManager.default.fileExists(atPath: goneURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stayURL.path))
        // Unplugging a phone whose snapshot was never written is ordinary, not
        // an error.
        XCTAssertNoThrow(try registry.removeMetadata(forStableID: "mtp-never-written"))
    }

    func testSweepRemovesExpiredSnapshotsAndKeepsFreshOnes() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let lifetime: TimeInterval = 3600

        let staleURL = registry.metadataSnapshotURL(forStableID: "mtp-stale")
        let freshURL = registry.metadataSnapshotURL(forStableID: "mtp-fresh")
        try FileManager.default.createDirectory(
            at: staleURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("[]".utf8).write(to: staleURL)
        try Data("[]".utf8).write(to: freshURL)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-(lifetime + 60))],
            ofItemAtPath: staleURL.path
        )

        let removed = try registry.removeExpiredMetadata(olderThan: lifetime)

        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshURL.path))
    }

    func testSweepOfAnAbsentMetadataDirectoryIsNotAnError() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)

        XCTAssertEqual(try registry.removeExpiredMetadata(), 0)
    }

    func testQuitDiscardsTheSavedDescriptorsAndTheirSerial() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)

        try registry.saveDevices([makeDescriptor()])
        XCTAssertFalse(try registry.loadDevices().isEmpty)

        try registry.removeAllDevices()

        XCTAssertTrue(try registry.loadDevices().isEmpty)
        // Quitting twice is ordinary, not an error.
        XCTAssertNoThrow(try registry.removeAllDevices())
    }

    func testDescriptorsLastSeenConnectedTooLongAgoAreRefusedAndDeleted() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let lifetime: TimeInterval = 3600

        try registry.saveDevices([makeDescriptor()])

        // Every reader honours the bound, so an extension launched before the
        // app next runs cannot resolve a descriptor the sweep would have taken.
        let loaded = try registry.loadDevices(
            olderThan: lifetime,
            now: Date().addingTimeInterval(lifetime + 60)
        )

        XCTAssertTrue(loaded.isEmpty)
        XCTAssertTrue(try registry.loadDevices().isEmpty)
    }

    func testTouchingKeepsAConnectedDeviceFromExpiring() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let lifetime: TimeInterval = 3600
        let descriptor = makeDescriptor()

        try registry.saveDevices([descriptor])
        // The file is only rewritten when the list changes, so a phone left
        // plugged in for days would otherwise be swept while still connected.
        try registry.touchDevices(now: Date().addingTimeInterval(lifetime))

        let stillHere = try registry.loadDevices(
            olderThan: lifetime,
            now: Date().addingTimeInterval(lifetime + 60)
        )

        XCTAssertEqual(stillHere, [descriptor])
        XCTAssertFalse(
            try registry.removeExpiredDevices(
                olderThan: lifetime,
                now: Date().addingTimeInterval(lifetime + 60)
            )
        )
    }

    func testSweepTakesDescriptorsNothingHasSeenConnected() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let lifetime: TimeInterval = 3600

        try registry.saveDevices([makeDescriptor()])

        XCTAssertTrue(
            try registry.removeExpiredDevices(
                olderThan: lifetime,
                now: Date().addingTimeInterval(lifetime + 60)
            )
        )
        // Nothing left to take on the next launch.
        XCTAssertFalse(try registry.removeExpiredDevices(olderThan: lifetime))
    }

    func testRemovingAllMetadataDiscardsEverySnapshot() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let descriptor = makeDescriptor()

        let snapshotURL = registry.metadataSnapshotURL(for: descriptor)
        try FileManager.default.createDirectory(
            at: snapshotURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("[]".utf8).write(to: snapshotURL)

        try registry.removeAllMetadata()

        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        // Removal runs on every quit, including the ones where no device was
        // ever browsed, so a missing directory has to be a success.
        XCTAssertNoThrow(try registry.removeAllMetadata())
    }

    private func makeDescriptor() -> MTPDeviceDescriptor {
        MTPDeviceDescriptor(
            stableID: "mtp-0123456789abcdef",
            manufacturer: "Google",
            model: "Pixel",
            serialNumber: "private-serial",
            vendorID: 0x18d1,
            productID: 0x4ee1,
            busLocation: 1,
            deviceNumber: 2,
            storages: [
                MTPStorageDescriptor(
                    id: 0x0001_0001,
                    name: "Internal shared storage",
                    volumeIdentifier: nil,
                    capacityBytes: 128_000_000_000,
                    freeBytes: 32_000_000_000
                )
            ],
            availability: .ready,
            statusDetail: nil
        )
    }
}
