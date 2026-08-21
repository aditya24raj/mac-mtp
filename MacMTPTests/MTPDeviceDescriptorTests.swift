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
