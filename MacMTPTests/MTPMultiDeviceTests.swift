import XCTest

final class MTPMultiDeviceTests: XCTestCase {
    private typealias Key = LibMTPDeviceDiscovery.USBKey

    func testSecondPhoneIsDiscoveredWithoutOpeningMountedPhoneEvenWhenMetadataExpires() {
        let mounted = device(id: "mtp-0123456789abcdef", number: 1)
        let second = device(id: "mtp-0123456789abcdee", number: 2)
        var opened: [Key] = []
        let result = LibMTPDeviceDiscovery.resolveDevices(
            keys: [Key(mounted), Key(second)],
            cachedDevicesByUSBKey: [Key(mounted): mounted],
            reservedKeys: [Key(mounted)],
            presentCachedDevices: [mounted],
            refreshesMetadata: true
        ) { key in
            opened.append(key)
            return second
        }
        XCTAssertEqual(opened, [Key(second)])
        XCTAssertEqual(Set(result.map(\.stableID)), [mounted.stableID, second.stableID])
    }

    func testMountedPhoneOmittedByLibMTPIsRetainedAlongsideNewPhone() {
        let mounted = device(id: "mtp-0123456789abcdef", number: 1)
        let second = device(id: "mtp-0123456789abcdee", number: 2)
        let result = LibMTPDeviceDiscovery.resolveDevices(
            keys: [Key(second)],
            cachedDevicesByUSBKey: [Key(mounted): mounted],
            reservedKeys: [Key(mounted)],
            presentCachedDevices: [mounted],
            refreshesMetadata: false
        ) { _ in second }
        XCTAssertEqual(Set(result.map(\.stableID)), [mounted.stableID, second.stableID])
    }

    func testDisconnectedPhoneIsRemovedWithoutDroppingRemainingPhone() {
        let removed = device(id: "mtp-0123456789abcdef", number: 1)
        let remaining = device(id: "mtp-0123456789abcdee", number: 2)
        let result = LibMTPDeviceDiscovery.resolveDevices(
            keys: [Key(remaining)],
            cachedDevicesByUSBKey: [Key(removed): removed, Key(remaining): remaining],
            reservedKeys: [Key(removed), Key(remaining)],
            presentCachedDevices: [remaining],
            refreshesMetadata: true
        ) { _ in
            XCTFail("A reserved session must not be opened")
            return remaining
        }
        XCTAssertEqual(result, [remaining])
    }

    func testUnmountedPhoneCanRefreshMetadataAgain() {
        let phone = device(id: "mtp-0123456789abcdef", number: 1)
        var refreshed = phone
        refreshed.friendlyName = "Updated name"
        let result = LibMTPDeviceDiscovery.resolveDevices(
            keys: [Key(phone)], cachedDevicesByUSBKey: [Key(phone): phone],
            reservedKeys: [], presentCachedDevices: [phone], refreshesMetadata: true
        ) { _ in refreshed }
        XCTAssertEqual(result, [refreshed])
    }

    func testSameNameDevicesUseDistinctStablePathResourcesEvenWithCommonIDPrefix() throws {
        let dir = URL(fileURLWithPath: "/tmp/devices", isDirectory: true)
        let firstID = "mtp-0123456789abcdef"
        let secondID = "mtp-0123456789abcdee"
        let first = try MTPMountContract.pathResourceURL(for: firstID, in: dir)
        let second = try MTPMountContract.pathResourceURL(for: secondID, in: dir)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, try MTPMountContract.pathResourceURL(for: firstID, in: dir))
        XCTAssertThrowsError(try MTPMountContract.pathResourceURL(for: "../phone", in: dir))
    }

    func testSeriallessPhonesOnSameBusHaveDifferentIdentities() {
        let first = MTPDeviceDescriptor.makeStableID(
            serialNumber: nil, vendorID: 0x18d1, productID: 0x4ee1,
            busLocation: 1, deviceNumber: 1
        )
        let second = MTPDeviceDescriptor.makeStableID(
            serialNumber: nil, vendorID: 0x18d1, productID: 0x4ee1,
            busLocation: 1, deviceNumber: 2
        )
        XCTAssertNotEqual(first, second)
    }

    private func device(id: String, number: UInt8) -> MTPDeviceDescriptor {
        MTPDeviceDescriptor(
            stableID: id, manufacturer: "Google", model: "Pixel", serialNumber: id,
            vendorID: 0x18d1, productID: 0x4ee1, busLocation: 1, deviceNumber: number,
            storages: [MTPStorageDescriptor(id: 1, name: "Internal", volumeIdentifier: nil,
                                            capacityBytes: 100, freeBytes: 50)],
            availability: .ready, statusDetail: nil
        )
    }
}
