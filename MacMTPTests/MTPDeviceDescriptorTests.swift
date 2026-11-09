import XCTest

final class MTPDeviceDescriptorTests: XCTestCase {
    func testSerialProducesStablePrivacyPreservingIdentity() {
        let first = MTPDeviceDescriptor.makeStableID(
            serialNumber: "  ABC123  ",
            vendorID: 0x18d1,
            productID: 0x4ee1,
            busLocation: 0x0010_0000,
            deviceNumber: 2
        )
        let second = MTPDeviceDescriptor.makeStableID(
            serialNumber: "abc123",
            vendorID: 0xffff,
            productID: 0xffff,
            busLocation: 0xffff_ffff,
            deviceNumber: 2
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
            busLocation: 0x0010_0000,
            deviceNumber: 2
        )
        let same = MTPDeviceDescriptor.makeStableID(
            serialNumber: " ",
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 0x0010_0000,
            deviceNumber: 2
        )
        let differentPort = MTPDeviceDescriptor.makeStableID(
            serialNumber: nil,
            vendorID: 0x04e8,
            productID: 0x6860,
            busLocation: 0x0020_0000,
            deviceNumber: 2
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

    func testFriendlyNameTakesPrecedenceWithoutChangingModelOrIdentity() {
        let original = makeDescriptor()
        var named = original
        named.friendlyName = "  My Galaxy \n"

        XCTAssertEqual(named.displayName, "My Galaxy")
        XCTAssertEqual(named.model, original.model)
        XCTAssertEqual(named.stableID, original.stableID)
    }

    func testBlankFriendlyNameFallsBackToModel() {
        var descriptor = makeDescriptor()
        descriptor.friendlyName = " \n\t "
        XCTAssertEqual(descriptor.displayName, "Pixel")
        descriptor.friendlyName = nil
        XCTAssertEqual(descriptor.displayName, "Pixel")
    }

    func testOldSnapshotsDecodeWithoutFriendlyNameAndNewNamesRoundTrip() throws {
        let encoder = JSONEncoder()
        var descriptor = makeDescriptor()
        descriptor.friendlyName = "My Galaxy"
        let data = try encoder.encode(descriptor)
        XCTAssertEqual(try JSONDecoder().decode(MTPDeviceDescriptor.self, from: data), descriptor)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "friendlyName")
        let oldData = try JSONSerialization.data(withJSONObject: legacy)
        let decoded = try JSONDecoder().decode(MTPDeviceDescriptor.self, from: oldData)
        XCTAssertNil(decoded.friendlyName)
        XCTAssertEqual(decoded.displayName, "Pixel")
    }

    func testRegistryRoundTripsDevice() throws {
        let directoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }

        let registry = MTPDeviceRegistry(directoryURL: directoryURL)
        let descriptor = makeDescriptor()
        try registry.saveDevices([descriptor])

        XCTAssertEqual(try registry.loadDevices(), [descriptor])
    }

    func testRegistryCanDiscardSavedDescriptorsAndTheirSerial() throws {
        let directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MTPRegistryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directoryURL) }
        let registry = MTPDeviceRegistry(directoryURL: directoryURL)

        try registry.saveDevices([makeDescriptor()])
        XCTAssertFalse(try registry.loadDevices().isEmpty)

        try registry.removeAllDevices()

        XCTAssertTrue(try registry.loadDevices().isEmpty)
        // Removing an already-empty registry is ordinary, not an error.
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
