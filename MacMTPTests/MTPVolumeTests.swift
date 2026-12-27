import FSKit
import XCTest

final class MTPVolumeTests: XCTestCase {
    func testSharedMountContractRoundTripsPathResourceAndRejectsTraversal() throws {
        let dir = URL(fileURLWithPath: "/tmp/devices", isDirectory: true)
        let stableID = "mtp-0123456789abcdef"
        let resourceURL = try MTPMountContract.pathResourceURL(for: stableID, in: dir)
        XCTAssertEqual(resourceURL.lastPathComponent, "\(stableID).macmtp")
        XCTAssertEqual(MTPMountContract.stableID(fromPathURL: resourceURL), stableID)

        XCTAssertThrowsError(try MTPMountContract.pathResourceURL(for: "../phone", in: dir))
        XCTAssertNil(MTPMountContract.stableID(fromPathURL: dir.appendingPathComponent("other.txt")))
        XCTAssertNil(MTPMountContract.stableID(fromPathURL: URL(string: "macmtp://\(stableID)")!))
    }

    func testRootExposesCustomVolumeIconXattrAndVirtualIconFile() async throws {
        let iconBytes = Data([0x69, 0x63, 0x6E, 0x73, 0x00, 0x00, 0x00, 0x08])
        let volume = makeVolume(backend: FakeMTPBackend(), volumeIconData: iconBytes)
        let root = MTPFSItem(identifier: .rootDirectory, payload: .root)

        XCTAssertFalse(volume.xattrOperationsInhibited)
        XCTAssertEqual(volume.supportedXattrNames(for: root).map(\.string), [MTPVolume.finderInfoXattrName])

        let (xattrData, xattrError): (Data?, (any Error)?) = await withCheckedContinuation { continuation in
            volume.getXattr(named: FSFileName(string: MTPVolume.finderInfoXattrName), of: root) { data, error in
                continuation.resume(returning: (data, error))
            }
        }
        XCTAssertNil(xattrError)
        XCTAssertEqual(xattrData, MTPVolume.customIconFinderInfo)

        let setError: NSError? = await withCheckedContinuation { continuation in
            volume.setXattr(
                named: FSFileName(string: MTPVolume.finderInfoXattrName),
                to: Data(count: 32),
                on: root,
                policy: .alwaysSet
            ) { error in
                continuation.resume(returning: error as NSError?)
            }
        }
        XCTAssertEqual(setError?.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(setError?.code, Int(POSIXErrorCode.EROFS.rawValue))

        let (isIconItem, lookedUpName, iconXattrsEmpty, hasLookupError): (Bool, String?, Bool, Bool) =
            await withCheckedContinuation { continuation in
                volume.lookupItem(named: FSFileName(string: MTPVolume.volumeIconFileName), inDirectory: root) { item, name, error in
                    let iconItem = item as? MTPFSItem
                    let xattrsEmpty = iconItem.map { volume.supportedXattrNames(for: $0).isEmpty } ?? false
                    continuation.resume(returning: (
                        iconItem?.isVolumeIcon == true,
                        name?.string,
                        xattrsEmpty,
                        error != nil
                    ))
                }
            }
        XCTAssertFalse(hasLookupError)
        XCTAssertEqual(lookedUpName, MTPVolume.volumeIconFileName)
        XCTAssertTrue(isIconItem)
        XCTAssertTrue(iconXattrsEmpty)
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
        // The fixture read parks until it is cancelled rather than sleeping, so
        // nothing here depends on a timer outlasting the cancellation path. The
        // read cannot finish on its own, and the handshake below puts it inside
        // the backend before the cable is pulled.
        backend.readBehavior = .blockUntilCancelled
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

        switch await Self.outcome(of: read) {
        case .failed(let error):
            // Expected: the volume cancels all tracked FSKit operations.
            XCTAssertTrue(
                error is CancellationError,
                "Expected the read to be cancelled, not to fail with \(error)"
            )
        case .succeeded:
            XCTFail("Expected the in-flight read to be cancelled, not to return data")
        case .unresolved:
            XCTFail("The in-flight read was neither cancelled nor finished")
        }
        XCTAssertEqual(backend.invalidationHistory, [true])
    }

    private enum ReadOutcome {
        case failed(any Error)
        case succeeded
        /// The read was still running when the bound ran out.
        case unresolved
    }

    /// How a tracked read ended.
    ///
    /// Cancelling a parked read takes no measurable time, so the bound is not a
    /// race this test is tuned to win. It is here so that a volume which stops
    /// cancelling its tracked operations fails this test instead of hanging the
    /// suite on a read nothing else can end.
    private static func outcome(
        of read: Task<Data, Error>,
        within bound: Duration = .seconds(5)
    ) async -> ReadOutcome {
        let outcome = await withTaskGroup(of: ReadOutcome.self) { group in
            group.addTask {
                do {
                    _ = try await read.value
                    return .succeeded
                } catch {
                    return .failed(error)
                }
            }
            group.addTask {
                try? await Task.sleep(for: bound)
                return .unresolved
            }
            let first = await group.next() ?? .unresolved
            // Awaiting a task's value ignores the waiter's own cancellation, so
            // it is the read itself that has to be ended for the group to drain
            // once the answer is known.
            read.cancel()
            group.cancelAll()
            return first
        }
        return outcome
    }

    private func makeVolume(
        backend: FakeMTPBackend,
        volumeIconData: Data? = nil
    ) -> MTPVolume {
        MTPVolume(descriptor: Self.descriptor, backend: backend, volumeIconData: volumeIconData)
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
