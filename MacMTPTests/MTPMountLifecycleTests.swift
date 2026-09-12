import XCTest

/// The mount table's half of the FSKit lifecycle: which volume a resource owns,
/// and what surviving mounts are left after one of them goes away.
final class MTPMountLifecycleTests: XCTestCase {
    func testASecondDeviceMountsAlongsideTheFirstRatherThanOverIt() async throws {
        let mounts = MTPMountTable()
        let phone = Resource()
        let tablet = Resource()

        let first = try await mounts.volume(for: Self.phoneID, resource: phone) {
            Self.makeVolume(stableID: Self.phoneID)
        }
        let second = try await mounts.volume(for: Self.tabletID, resource: tablet) {
            Self.makeVolume(stableID: Self.tabletID)
        }

        XCTAssertFalse(first === second)
        XCTAssertEqual(mounts.selectors, [Self.phoneID, Self.tabletID].sorted())
        XCTAssertTrue(mounts.volume(for: Self.phoneID) === first)
        XCTAssertTrue(mounts.volume(for: Self.tabletID) === second)
    }

    func testUnloadingOneResourceLeavesEveryOtherDeviceMounted() async throws {
        let mounts = MTPMountTable()
        let phone = Resource()
        let tablet = Resource()
        let first = try await mounts.volume(for: Self.phoneID, resource: phone) {
            Self.makeVolume(stableID: Self.phoneID)
        }
        let second = try await mounts.volume(for: Self.tabletID, resource: tablet) {
            Self.makeVolume(stableID: Self.tabletID)
        }

        XCTAssertTrue(mounts.removeVolume(loadedFrom: phone) === first)

        XCTAssertEqual(mounts.selectors, [Self.tabletID])
        XCTAssertFalse(mounts.isEmpty)
        XCTAssertTrue(mounts.volume(for: Self.tabletID) === second)

        XCTAssertTrue(mounts.removeVolume(loadedFrom: tablet) === second)
        XCTAssertTrue(mounts.isEmpty)
    }

    func testAnUnknownResourceUnloadsNothing() async throws {
        let mounts = MTPMountTable()
        let phone = Resource()
        _ = try await mounts.volume(for: Self.phoneID, resource: phone) {
            Self.makeVolume(stableID: Self.phoneID)
        }

        XCTAssertNil(mounts.removeVolume(loadedFrom: Resource()))
        XCTAssertEqual(mounts.selectors, [Self.phoneID])
    }

    func testConcurrentLoadsOfOneDeviceShareASingleConnection() async throws {
        let mounts = MTPMountTable()
        let resource = Resource()
        let gate = ConnectionGate()

        async let first = mounts.volume(for: Self.phoneID, resource: resource) {
            await gate.waitForRelease()
            return Self.makeVolume(stableID: Self.phoneID)
        }
        async let second = mounts.volume(for: Self.phoneID, resource: resource) {
            await gate.waitForRelease()
            return Self.makeVolume(stableID: Self.phoneID)
        }
        // Both loads are waiting on the same device before either can finish,
        // which is the ordering a second mount of one phone has to survive.
        await gate.waitForOneEntry()
        await gate.release()

        let volumes = try await [first, second]
        let connections = await gate.entryCount
        XCTAssertTrue(volumes[0] === volumes[1])
        XCTAssertEqual(connections, 1)
        XCTAssertEqual(mounts.selectors, [Self.phoneID])
    }

    func testAFailedLoadLeavesNoMountAndDoesNotPoisonTheNextAttempt() async throws {
        let mounts = MTPMountTable()
        let resource = Resource()

        do {
            _ = try await mounts.volume(for: Self.phoneID, resource: resource) {
                throw MTPBackendError.deviceUnavailable("No MTP device is connected.")
            }
            XCTFail("Expected the load to fail")
        } catch {
            XCTAssertEqual(error as? MTPBackendError, .deviceUnavailable("No MTP device is connected."))
        }
        XCTAssertTrue(mounts.isEmpty)

        let retried = try await mounts.volume(for: Self.phoneID, resource: resource) {
            Self.makeVolume(stableID: Self.phoneID)
        }
        XCTAssertTrue(mounts.volume(for: Self.phoneID) === retried)
    }

    /// Stands in for the `FSResource` FSKit hands to load and unload. The table
    /// only ever compares these by identity, and this one holds nothing to
    /// race over.
    private final class Resource: @unchecked Sendable {}

    /// Holds every `connect` closure inside the table until the test has both
    /// of them there, so "two mounts raced" is a fact rather than a hope.
    private actor ConnectionGate {
        private(set) var entryCount = 0
        private var isReleased = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var entryWaiters: [CheckedContinuation<Void, Never>] = []

        func waitForRelease() async {
            entryCount += 1
            entryWaiters.forEach { $0.resume() }
            entryWaiters.removeAll()
            guard !isReleased else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func waitForOneEntry() async {
            guard entryCount == 0 else { return }
            await withCheckedContinuation { entryWaiters.append($0) }
        }

        func release() {
            isReleased = true
            waiters.forEach { $0.resume() }
            waiters.removeAll()
        }
    }

    private static let phoneID = "mtp-0123456789abcdef"
    private static let tabletID = "mtp-fedcba9876543210"

    private static func makeVolume(stableID: String) -> MTPVolume {
        MTPVolume(descriptor: descriptor(stableID: stableID), backend: FakeMTPBackend())
    }

    private static func descriptor(stableID: String) -> MTPDeviceDescriptor {
        MTPDeviceDescriptor(
            stableID: stableID,
            manufacturer: "Fixture",
            model: "Phone",
            serialNumber: stableID,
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
}
