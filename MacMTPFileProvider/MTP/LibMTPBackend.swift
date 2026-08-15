import CLibMTP
import Dispatch
import Foundation

final class LibMTPBackend: MTPBackend, @unchecked Sendable {
    private let cache: MTPMetadataCache
    private let session: LibMTPDeviceSession

    init(device: MTPDeviceDescriptor, metadataSnapshotURL: URL) {
        session = LibMTPDeviceSession(device: device)
        cache = MTPMetadataCache(
            rootItems: device.storages.map {
                MTPItem(
                    id: MTPItemID(storageID: $0.id),
                    storageID: $0.id,
                    parentID: nil,
                    name: $0.name,
                    kind: .storage,
                    size: nil
                )
            },
            snapshotURL: metadataSnapshotURL
        )
    }

    func cachedItem(for id: MTPItemID) -> MTPItem? {
        cache.item(for: id)
    }

    func invalidate() {
        session.close()
    }

    func rootItems() async throws -> [MTPItem] {
        cache.rootItems()
    }

    func workingSetItems() async throws -> [MTPItem] {
        // A phone can contain tens of thousands of objects. Return the durable
        // metadata snapshot already learned through browsing instead of walking
        // the entire device whenever File Provider asks for its working set.
        cache.allItems()
    }

    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        let container: MTPItem
        if let cached = cache.item(for: itemID) {
            container = cached
        } else {
            container = try await item(for: itemID)
        }
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(itemID)
        }

        let items = try await session.perform { handle in
                let parentObjectID: UInt32
                switch itemID.kind {
                case .storage:
                    parentObjectID = UInt32.max
                case .object:
                    parentObjectID = itemID.numericID
                }

                var current = LIBMTP_Get_Files_And_Folders(
                    handle,
                    container.storageID,
                    parentObjectID
                )
                if current == nil, let detail = Self.errorDetail(from: handle) {
                    throw MTPBackendError.operationFailed(detail)
                }

                var result: [MTPItem] = []
                while let file = current {
                    let next = file.pointee.next
                    result.append(Self.makeItem(from: file.pointee))
                    LIBMTP_destroy_file_t(file)
                    current = next
                }
                return result.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
        }
        cache.merge(items)
        return items
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        if let cached = cache.item(for: id) {
            return cached
        }
        guard id.kind == .object else {
            throw MTPBackendError.itemNotFound(id)
        }

        let item = try await session.perform { handle in
                guard let file = LIBMTP_Get_Filemetadata(handle, id.numericID) else {
                    if let detail = Self.errorDetail(from: handle) {
                        throw MTPBackendError.operationFailed(detail)
                    }
                    throw MTPBackendError.itemNotFound(id)
                }
                defer { LIBMTP_destroy_file_t(file) }
                return Self.makeItem(from: file.pointee)
        }
        cache.merge([item])
        return item
    }

    func fetchContents(of id: MTPItemID, to destination: URL) async throws {
        let requestedItem = try await item(for: id)
        guard requestedItem.kind == .file else {
            throw MTPBackendError.contentsUnavailable(id)
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        do {
            try await session.perform { handle in
                    let result = destination.path.withCString {
                        LIBMTP_Get_File_To_File(handle, id.numericID, $0, nil, nil)
                    }
                    guard result == 0 else {
                        throw MTPBackendError.operationFailed(
                            Self.errorDetail(from: handle) ?? "libmtp could not download object \(id.numericID)."
                        )
                    }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func makeItem(from file: LIBMTP_file_t) -> MTPItem {
        let parentID: MTPItemID = if file.parent_id == 0 || file.parent_id == UInt32.max {
            MTPItemID(storageID: file.storage_id)
        } else {
            MTPItemID(objectID: file.parent_id)
        }
        let name = String(cString: file.filename)
        let isFolder = file.filetype == LIBMTP_FILETYPE_FOLDER

        return MTPItem(
            id: MTPItemID(objectID: file.item_id),
            storageID: file.storage_id,
            parentID: parentID,
            name: name,
            kind: isFolder ? .folder : .file,
            size: isFolder ? nil : file.filesize,
            modificationDate: file.modificationdate > 0
                ? Date(timeIntervalSince1970: TimeInterval(file.modificationdate))
                : nil
        )
    }

    fileprivate static func openDevice(
        matching expected: MTPDeviceDescriptor
    ) throws -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        var rawDevices: UnsafeMutablePointer<LIBMTP_raw_device_t>?
        var count: Int32 = 0
        let detectionResult = LIBMTP_Detect_Raw_Devices(&rawDevices, &count)
        guard detectionResult == LIBMTP_ERROR_NONE, let rawDevices, count > 0 else {
            throw MTPBackendError.deviceUnavailable("No matching MTP device is connected.")
        }
        defer { LIBMTP_FreeMemory(rawDevices) }

        let candidates = (0..<Int(count))
            .map { rawDevices.advanced(by: $0) }
            .filter {
                $0.pointee.device_entry.vendor_id == expected.vendorID
                    && $0.pointee.device_entry.product_id == expected.productID
            }
            .sorted {
                ($0.pointee.bus_location == expected.busLocation ? 0 : 1)
                    < ($1.pointee.bus_location == expected.busLocation ? 0 : 1)
            }

        for rawDevice in candidates {
            guard let handle = LIBMTP_Open_Raw_Device_Uncached(rawDevice) else { continue }

            if let expectedSerial = normalized(expected.serialNumber) {
                let actualSerial = takeOwnedString(LIBMTP_Get_Serialnumber(handle))
                    .flatMap(normalized)
                guard actualSerial == expectedSerial else {
                    LIBMTP_Release_Device(handle)
                    continue
                }
            }

            return handle
        }

        throw MTPBackendError.deviceUnavailable(
            "The phone may be locked or another application may own its MTP session."
        )
    }

    private static func errorDetail(
        from device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> String? {
        var messages: [String] = []
        var current = LIBMTP_Get_Errorstack(device)
        while let error = current {
            if let text = error.pointee.error_text {
                messages.append(String(cString: text))
            }
            current = error.pointee.next
        }
        LIBMTP_Clear_Errorstack(device)
        return messages.isEmpty ? nil : messages.joined(separator: " ")
    }

    private static func takeOwnedString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { LIBMTP_FreeMemory(pointer) }
        return String(cString: pointer)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
}

private final class LibMTPDeviceSession: @unchecked Sendable {
    private let device: MTPDeviceDescriptor
    private var handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>?

    init(device: MTPDeviceDescriptor) {
        self.device = device
    }

    func perform<Output: Sendable>(
        _ operation: @escaping @Sendable (UnsafeMutablePointer<LIBMTP_mtpdevice_t>) throws -> Output
    ) async throws -> Output {
        try await MTPUSBExecutor.shared.perform { [self] in
            let activeHandle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
            if let handle {
                activeHandle = handle
            } else {
                activeHandle = try LibMTPBackend.openDevice(matching: device)
                handle = activeHandle
                warmUp(activeHandle)
            }

            do {
                return try operation(activeHandle)
            } catch {
                closeOnExecutor()
                throw error
            }
        }
    }

    func close() {
        MTPUSBExecutor.shared.performSynchronously { [self] in
            closeOnExecutor()
        }
    }

    private func closeOnExecutor() {
        guard let handle else { return }
        LIBMTP_Release_Device(handle)
        self.handle = nil
    }

    private func warmUp(_ handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>) {
        // Pixel's Android MTP responder can return `PTP Data Expected` when a
        // fresh session's first GetObjectHandles request targets a nested
        // folder. Enumerating each storage root first establishes the session.
        for storage in device.storages {
            var current = LIBMTP_Get_Files_And_Folders(
                handle,
                storage.id,
                UInt32.max
            )
            while let item = current {
                let next = item.pointee.next
                LIBMTP_destroy_file_t(item)
                current = next
            }
            LIBMTP_Clear_Errorstack(handle)
        }
    }
}

private final class MTPUSBExecutor: @unchecked Sendable {
    static let shared = MTPUSBExecutor()

    private let queue = DispatchQueue(label: "dev.mac-mtp.usb", qos: .userInitiated)

    private init() {
        LIBMTP_Init()
    }

    func perform<Output: Sendable>(
        _ operation: @escaping @Sendable () throws -> Output
    ) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Swift.Result { try operation() })
            }
        }
    }

    func performSynchronously(_ operation: @escaping @Sendable () -> Void) {
        queue.sync(execute: operation)
    }
}

private final class MTPMetadataCache: @unchecked Sendable {
    private let lock = NSLock()
    private let rootIDs: [MTPItemID]
    private let snapshotURL: URL
    private var itemsByID: [MTPItemID: MTPItem]

    init(rootItems: [MTPItem], snapshotURL: URL) {
        self.snapshotURL = snapshotURL
        rootIDs = rootItems.map(\.id)

        let storedItems = (try? JSONDecoder().decode(
            [MTPItem].self,
            from: Data(contentsOf: snapshotURL)
        )) ?? []
        itemsByID = Dictionary(uniqueKeysWithValues: storedItems.map { ($0.id, $0) })
        for item in rootItems {
            itemsByID[item.id] = item
        }
    }

    func item(for id: MTPItemID) -> MTPItem? {
        lock.withLock { itemsByID[id] }
    }

    func rootItems() -> [MTPItem] {
        lock.withLock { rootIDs.compactMap { itemsByID[$0] } }
    }

    func allItems() -> [MTPItem] {
        lock.withLock {
            itemsByID.values.sorted {
                if $0.kind == .storage, $1.kind != .storage { return true }
                if $0.kind != .storage, $1.kind == .storage { return false }
                return $0.id.rawValue < $1.id.rawValue
            }
        }
    }

    func merge(_ items: [MTPItem]) {
        let snapshot = lock.withLock {
            for item in items {
                itemsByID[item.id] = item
            }
            return Array(itemsByID.values)
        }

        do {
            try FileManager.default.createDirectory(
                at: snapshotURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
        } catch {
            // Metadata persistence improves restart behavior but must not turn a
            // successful USB enumeration into a Finder-visible failure.
        }
    }
}

struct UnavailableMTPBackend: MTPBackend, Sendable {
    let detail: String

    func cachedItem(for id: MTPItemID) -> MTPItem? { nil }
    func rootItems() async throws -> [MTPItem] { throw error }
    func workingSetItems() async throws -> [MTPItem] { throw error }
    func children(of itemID: MTPItemID) async throws -> [MTPItem] { throw error }
    func item(for id: MTPItemID) async throws -> MTPItem { throw error }
    func fetchContents(of id: MTPItemID, to destination: URL) async throws { throw error }

    private var error: MTPBackendError { .deviceUnavailable(detail) }
}
