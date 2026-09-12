import Foundation

/// Deterministic read-only backend used by the FSKit adapter tests.
final class FakeMTPBackend: MTPReadOnlyBackend, @unchecked Sendable {
    enum FixtureIDs {
        static let internalStorage = MTPItemID(storageID: 0x0001_0001)
        static let dcim = internalStorage.appending("DCIM")
        static let camera = dcim.appending("Camera")
        static let download = internalStorage.appending("Download")
        static let image1 = camera.appending("IMG_0001.jpg")
        static let image2 = camera.appending("IMG_0002.jpg")
        static let hello = download.appending("hello.txt")
    }

    static let helloText = "Hello from mac-mtp.\n"

    private let lock = NSLock()
    private var roots: [MTPItem]
    private var snapshots: [MTPItemID: [MTPItem]]
    private var stagedSnapshots: [MTPItemID: [MTPItem]] = [:]
    private var contents: [MTPItemID: Data]
    private var snapshotCounts: [MTPItemID: Int] = [:]
    private var invalidations: [Bool] = []
    private var readEntryWaiters: [CheckedContinuation<Void, Never>] = []
    private var unclaimedReadEntries = 0
    var readDelay: Duration = .zero

    init() {
        let hello = Data(Self.helloText.utf8)
        let jpeg = Data([0xff, 0xd8, 0xff, 0xd9])
        let storage = MTPItem(storageID: 0x0001_0001, name: "Internal Storage")
        let dcim = MTPItem(id: FixtureIDs.dcim, kind: .folder, size: nil)
        let camera = MTPItem(id: FixtureIDs.camera, kind: .folder, size: nil)
        let download = MTPItem(id: FixtureIDs.download, kind: .folder, size: nil)
        let image1 = MTPItem(id: FixtureIDs.image1, kind: .file, size: UInt64(jpeg.count))
        let image2 = MTPItem(id: FixtureIDs.image2, kind: .file, size: UInt64(jpeg.count))
        let helloItem = MTPItem(id: FixtureIDs.hello, kind: .file, size: UInt64(hello.count))

        roots = [storage]
        snapshots = [
            FixtureIDs.internalStorage: [dcim, download],
            FixtureIDs.dcim: [camera],
            FixtureIDs.camera: [image1, image2],
            FixtureIDs.download: [helloItem],
        ]
        contents = [FixtureIDs.image1: jpeg, FixtureIDs.image2: jpeg, FixtureIDs.hello: hello]
    }

    func rootItems() async throws -> [MTPItem] { lock.withLock { roots } }

    func directorySnapshot(of itemID: MTPItemID) async throws -> [MTPItem] {
        try lock.withLock {
            snapshotCounts[itemID, default: 0] += 1
            if let fresh = stagedSnapshots.removeValue(forKey: itemID) {
                snapshots[itemID] = fresh
            }
            guard let items = snapshots[itemID] else {
                if contents[itemID] != nil { throw MTPBackendError.notAContainer(itemID) }
                throw MTPBackendError.itemNotFound(itemID)
            }
            return items
        }
    }

    func readContents(of id: MTPItemID, offset: UInt64, length: Int) async throws -> Data {
        guard length >= 0 else { throw MTPBackendError.operationFailed("A negative read was requested.") }
        noteReadStarted()
        if readDelay != .zero { try await Task.sleep(for: readDelay) }
        try Task.checkCancellation()
        return try lock.withLock {
            guard let data = contents[id] else {
                if snapshots[id] != nil { throw MTPBackendError.contentsUnavailable(id) }
                throw MTPBackendError.itemNotFound(id)
            }
            guard offset < UInt64(data.count), length > 0 else { return Data() }
            let start = Int(offset)
            let end = min(data.count, start + length)
            return data.subdata(in: start..<end)
        }
    }

    func invalidate(deviceDisconnected: Bool) {
        lock.withLock { invalidations.append(deviceDisconnected) }
    }

    func stageFreshSnapshot(_ items: [MTPItem], for folder: MTPItemID) {
        lock.withLock { stagedSnapshots[folder] = items }
    }

    func snapshotRequestCount(for folder: MTPItemID) -> Int {
        lock.withLock { snapshotCounts[folder, default: 0] }
    }

    var invalidationHistory: [Bool] { lock.withLock { invalidations } }

    /// Suspends until a `readContents` call has entered the backend. A test
    /// that wants to interrupt an in-flight read has to wait for this rather
    /// than for a yield: without the handshake the interruption can land
    /// before the read starts, and the volume then reports the closed device
    /// instead of the cancellation the test is trying to observe.
    func waitForReadToStart() async {
        await withCheckedContinuation { continuation in
            let alreadyStarted: Bool = lock.withLock {
                guard unclaimedReadEntries > 0 else {
                    readEntryWaiters.append(continuation)
                    return false
                }
                unclaimedReadEntries -= 1
                return true
            }
            if alreadyStarted { continuation.resume() }
        }
    }

    private func noteReadStarted() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            guard !readEntryWaiters.isEmpty else {
                unclaimedReadEntries += 1
                return nil
            }
            return readEntryWaiters.removeFirst()
        }
        waiter?.resume()
    }
}
