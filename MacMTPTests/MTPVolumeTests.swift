import FSKit
import XCTest

final class MTPVolumeTests: XCTestCase {
    func testSharedMountContractSanitizesAndRoundTripsCarrier() throws {
        let mount = try MTPMountContract.mountPoint(displayName: " Phone:/\n ")
        XCTAssertEqual(mount.path, "/Volumes/Mac MTP - Phone--")

        let stableID = "mtp-0123456789abcdef"
        let payload = try MTPMountContract.carrierPayload(stableID: stableID)
        XCTAssertEqual(try MTPMountContract.stableID(fromCarrierHeader: payload), stableID)
    }

    func testWriteIsRejectedWithEROFS() async throws {
        let backend = FakeMTPBackend()
        let volume = makeVolume(backend: backend)
        let model = MTPItem(
            id: FakeMTPBackend.FixtureIDs.hello,
            kind: .file,
            size: UInt64(FakeMTPBackend.helloText.utf8.count)
        )
        let item = MTPFSItem(
            identifier: FSItem.Identifier(rawValue: 42)!,
            payload: .item(model)
        )

        let error: NSError? = await withCheckedContinuation { continuation in
            volume.write(contents: Data("x".utf8), to: item, at: 0) { count, error in
                XCTAssertEqual(count, 0)
                continuation.resume(returning: error as NSError?)
            }
        }

        XCTAssertEqual(error?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(error?.code, Int(POSIXErrorCode.EROFS.rawValue))
    }

    func testPhysicalDisconnectCancelsTrackedReadAndInvalidatesHandle() async throws {
        let backend = FakeMTPBackend()
        backend.readDelay = .seconds(30)
        let volume = makeVolume(backend: backend)
        let item = MTPItem(
            id: FakeMTPBackend.FixtureIDs.hello,
            kind: .file,
            size: UInt64(FakeMTPBackend.helloText.utf8.count)
        )
        let read = Task {
            try await volume.trackedReadData(from: item, offset: 0, length: 4)
        }
        await backend.waitForReadToStart()

        volume.invalidate(deviceDisconnected: true)

        do {
            _ = try await read.value
            XCTFail("Expected the in-flight read to be cancelled")
        } catch is CancellationError {
            // Expected: the volume cancels all tracked FSKit operations.
        }
        XCTAssertEqual(backend.invalidationHistory, [true])
    }

    private func makeVolume(backend: FakeMTPBackend) -> MTPVolume {
        MTPVolume(descriptor: Self.descriptor, backend: backend)
    }

    private static let descriptor = MTPDeviceDescriptor(
        stableID: "mtp-0123456789abcdef",
        manufacturer: "Fixture",
        model: "Phone",
        serialNumber: "fixture",
        vendorID: 1,
        productID: 2,
        busLocation: 3,
        deviceNumber: 4,
        storages: [
            MTPStorageDescriptor(
                id: 0x0001_0001,
                name: "Internal Storage",
                volumeIdentifier: nil,
                capacityBytes: 1_000,
                freeBytes: 500
            )
        ],
        availability: .ready,
        statusDetail: nil
    )
}
