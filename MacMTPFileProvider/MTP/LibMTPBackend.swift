import CLibMTP
import Darwin
import Dispatch
import Foundation
import OSLog

final class LibMTPBackend: MTPBackend, @unchecked Sendable {
    private static let logger = Logger(
        subsystem: "dev.macmtp.prototype",
        category: "mtp-backend"
    )
    private static let bulkFolderThreshold = 100

    private let cache: MTPMetadataCache
    private let childHandleCache = MTPChildHandleCache()
    private let folderSnapshotCache = MTPFolderSnapshotCache()
    private let bulkMetadata = MTPBulkMetadataSupport()
    private let thumbnailSupport = MTPThumbnailSupport()
    private let session: LibMTPDeviceSession
    private let deviceID: String

    init(device: MTPDeviceDescriptor, metadataSnapshotURL: URL) {
        deviceID = device.stableID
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
        // Only in-memory browse state is dropped. The MTP handle stays open for
        // the life of the process; see MTPDeviceHandleRegistry.
        childHandleCache.removeAll()
        folderSnapshotCache.removeAll()
    }

    func rootItems() async throws -> [MTPItem] {
        cache.rootItems()
    }

    func workingSetItems() async throws -> [MTPItem] {
        // Publishing every browsed phone object here makes fileproviderd ingest
        // tens of thousands of records before it services an interactive Finder
        // folder request. The provider does not yet track materialized items, so
        // keep this bounded to the stable storage roots for the read-only phase.
        cache.rootItems()
    }

    func children(of itemID: MTPItemID) async throws -> [MTPItem] {
        var offset = 0
        var result: [MTPItem] = []

        while true {
            let page = try await childrenPage(of: itemID, offset: offset, limit: 100)
            result.append(contentsOf: page.items)
            guard let nextOffset = page.nextOffset else { break }
            offset = nextOffset
        }

        return result.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage {
        let container: MTPItem
        if let cached = cache.item(for: itemID) {
            container = cached
        } else {
            container = try await item(for: itemID)
        }
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(itemID)
        }

        var handles: [UInt32]
        if offset > 0, let cachedHandles = childHandleCache.handles(for: itemID) {
            handles = cachedHandles
        } else {
            let listingStart = DispatchTime.now()
            folderSnapshotCache.remove(for: itemID)
            // A folder is only listable once its own ancestors have been listed
            // in this session.
            try await ensureAddressable(itemID)
            let deviceID = self.deviceID
            handles = try await session.perform { handle in
                let handles = try Self.childHandles(of: container, handle: handle)
                MTPDeviceHandleRegistry.shared.markListed(itemID, forDevice: deviceID)
                return handles
            }
            childHandleCache.store(handles, for: itemID)
            Self.logger.info(
                "Listed \(handles.count) child handles in \(Self.milliseconds(since: listingStart)) ms"
            )

            if bulkMetadata.isEnabled, handles.count >= Self.bulkFolderThreshold {
                let bulkStart = DispatchTime.now()
                let liveHandles = Set(handles)
                // MTP reports objects directly inside a storage with parent
                // object 0, so a storage root is queryable the same way. Its
                // results are still narrowed to this storage by `liveHandles`.
                let parentHandle: UInt32 = switch itemID.kind {
                case .storage: 0
                case .object: itemID.numericID
                }
                if let bulkItems = try await session.perform({ handle in
                    Self.bulkChildren(
                        from: handle,
                        container: container,
                        parentID: itemID,
                        parentHandle: parentHandle
                    )
                }) {
                    let liveItems = bulkItems.filter { liveHandles.contains($0.id.numericID) }
                    let maximumMissing = max(3, handles.count / 100)
                    if handles.count - liveItems.count <= maximumMissing {
                        let sortedItems = liveItems.sorted {
                            $0.name.localizedStandardCompare($1.name) == .orderedAscending
                        }
                        let isConsistent = try await session.perform { handle in
                            Self.bulkResultsMatchPerObjectMetadata(sortedItems, from: handle)
                        }
                        guard isConsistent else {
                            // Wrong-but-plausible values mean this build is
                            // misreading libmtp's layout. Per-object metadata is
                            // the only trustworthy source for the rest of the
                            // session.
                            bulkMetadata.disable()
                            Self.logger.error(
                                "Bulk folder metadata disagreed with per-object metadata; disabling it for this session"
                            )
                            folderSnapshotCache.remove(for: itemID)
                            return try await childrenPage(of: itemID, offset: offset, limit: limit)
                        }
                        folderSnapshotCache.store(sortedItems, for: itemID)
                        handles = sortedItems.map(\.id.numericID)
                        childHandleCache.store(handles, for: itemID)
                        cache.merge(sortedItems)
                        Self.logger.info(
                            "Loaded \(sortedItems.count) items with bulk folder metadata in \(Self.milliseconds(since: bulkStart)) ms"
                        )
                    } else {
                        Self.logger.notice(
                            "Rejected incomplete bulk folder metadata: \(liveItems.count) of \(handles.count) handles"
                        )
                    }
                } else {
                    Self.logger.notice("Device rejected bulk folder metadata; using per-item fallback")
                }
            }
        }

        let safeOffset = min(max(0, offset), handles.count)
        let end = min(handles.count, safeOffset + max(1, limit))
        if let folderItems = folderSnapshotCache.items(for: itemID) {
            let nextOffset = end < folderItems.count ? end : nil
            if nextOffset == nil {
                cache.flush()
            }
            return MTPItemPage(
                items: Array(folderItems[safeOffset..<end]),
                nextOffset: nextOffset
            )
        }

        let requestedHandles = Array(handles[safeOffset..<end])
        let perItemStart = DispatchTime.now()
        let items = try await session.perform { handle in
            var result: [MTPItem] = []
            var consecutiveFailures = 0
            var lastFailure: String?

            for objectID in requestedHandles {
                guard let file = LIBMTP_Get_Filemetadata(handle, objectID) else {
                    consecutiveFailures += 1
                    lastFailure = Self.errorDetail(from: handle)
                        ?? "Object \(objectID) disappeared before its metadata was read."
                    // Android can briefly return handles for objects that were
                    // deleted or are being rewritten. Skip isolated failures,
                    // but stop promptly when the USB session itself is failing.
                    if consecutiveFailures >= 3 {
                        throw MTPBackendError.operationFailed(
                            lastFailure ?? "Several consecutive metadata requests failed."
                        )
                    }
                    continue
                }

                consecutiveFailures = 0
                result.append(Self.makeItem(from: file.pointee))
                LIBMTP_destroy_file_t(file)
            }
            return result
        }
        Self.logger.info(
            "Read \(items.count) items with per-object metadata in \(Self.milliseconds(since: perItemStart)) ms"
        )
        if !items.isEmpty {
            cache.merge(items)
        }
        let nextOffset = end < handles.count ? end : nil
        if nextOffset == nil {
            cache.flush()
        }
        return MTPItemPage(items: items, nextOffset: nextOffset)
    }

    /// Reads a few entries back through the per-object path this shim replaces.
    /// A libmtp whose structure layout differs from the one the shim mirrors
    /// returns plausible-looking values rather than an error, so the only real
    /// defense is comparing against metadata read the slow, supported way.
    private static func bulkResultsMatchPerObjectMetadata(
        _ items: [MTPItem],
        from handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> Bool {
        let sampleIndices = Set([0, items.count / 2, items.count - 1])
        for index in sampleIndices.sorted() {
            guard let item = items[safe: index] else { continue }
            guard let file = LIBMTP_Get_Filemetadata(handle, item.id.numericID) else {
                // The object disappeared between the two reads. That is normal
                // on a live phone and says nothing about the layout.
                LIBMTP_Clear_Errorstack(handle)
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }

            let verified = makeItem(from: file.pointee)
            guard verified.name == item.name,
                  verified.kind == item.kind,
                  verified.size == item.size
            else {
                return false
            }
        }
        return true
    }

    /// Makes an object addressable in the current MTP session.
    ///
    /// This responder answers metadata, thumbnail, and content requests for an
    /// object only after its parent folder has been listed in the session that
    /// asks. Measured on a Pixel 6a: from a fresh session, listing the storage
    /// root and then requesting a photo in DCIM/Camera fails on all three,
    /// while walking root then DCIM then Camera makes all three succeed.
    ///
    /// The durable metadata snapshot is what makes this reachable — it answers
    /// lookups without touching USB, so File Provider can ask to download a
    /// file whose folder this process never listed, which is what happens after
    /// a reconnect or an extension relaunch.
    private func ensureAddressable(_ id: MTPItemID) async throws {
        let ancestors = cachedAncestors(of: id)
        guard !ancestors.isEmpty else { return }

        let deviceID = self.deviceID
        try await session.perform { handle in
            for container in ancestors
            where !MTPDeviceHandleRegistry.shared.hasListed(container.id, forDevice: deviceID) {
                _ = try Self.childHandles(of: container, handle: handle)
                MTPDeviceHandleRegistry.shared.markListed(container.id, forDevice: deviceID)
            }
        }
    }

    /// The chain of containers above `id`, storage root first.
    private func cachedAncestors(of id: MTPItemID) -> [MTPItem] {
        var ancestors: [MTPItem] = []
        var cursor = cache.item(for: id)?.parentID

        while let parentID = cursor {
            guard let parent = cache.item(for: parentID) else { break }
            ancestors.append(parent)
            cursor = parent.parentID
            // Storage roots have no parent, so this terminates; the guard also
            // stops a corrupted snapshot from looping forever.
            if ancestors.count > 64 { break }
        }
        return ancestors.reversed()
    }

    private static func childHandles(
        of container: MTPItem,
        handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) throws -> [UInt32] {
        let parentObjectID: UInt32 = switch container.id.kind {
        case .storage: UInt32.max
        case .object: container.id.numericID
        }

        var pointer: UnsafeMutablePointer<UInt32>?
        let count = LIBMTP_Get_Children(
            handle,
            container.storageID,
            parentObjectID,
            &pointer
        )
        guard count >= 0 else {
            throw MTPBackendError.operationFailed(
                errorDetail(from: handle) ?? "libmtp could not list child object identifiers."
            )
        }
        guard count > 0, let pointer else { return [] }
        defer { free(pointer) }
        return Array(UnsafeBufferPointer(start: pointer, count: Int(count)))
    }

    private static func bulkChildren(
        from handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        container: MTPItem,
        parentID: MTPItemID,
        parentHandle: UInt32
    ) -> [MTPItem]? {
        var metadata: UnsafeMutablePointer<macmtp_child_metadata_t>?
        var count = 0
        guard macmtp_get_folder_children_metadata(
            handle,
            parentHandle,
            &metadata,
            &count
        ) == 0 else {
            return nil
        }
        defer { macmtp_free_folder_children_metadata(metadata, count) }
        guard let metadata, count > 0 else { return [] }

        return (0..<count).compactMap { index in
            let value = metadata[index]
            guard let filename = value.filename else { return nil }
            let isFolder = value.object_format == MACMTP_FORMAT_ASSOCIATION
            return MTPItem(
                id: MTPItemID(objectID: value.object_id),
                storageID: container.storageID,
                parentID: parentID,
                name: String(cString: filename),
                kind: isFolder ? .folder : .file,
                size: isFolder ? nil : value.object_size
            )
        }
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        if let cached = cache.item(for: id) {
            return cached
        }
        guard id.kind == .object else {
            throw MTPBackendError.itemNotFound(id)
        }

        try await ensureAddressable(id)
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

    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws {
        let requestedItem = try await item(for: id)
        guard requestedItem.kind == .file else {
            throw MTPBackendError.contentsUnavailable(id)
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        try await ensureAddressable(id)
        do {
            try await session.perform { handle in
                    let result = destination.path.withCString { path in
                        guard let progress else {
                            return LIBMTP_Get_File_To_File(handle, id.numericID, path, nil, nil)
                        }
                        // The callback runs on this queue inside the blocking C
                        // call, so passing the object unretained is safe: the
                        // caller holds it for the whole transfer.
                        return withExtendedLifetime(progress) {
                            LIBMTP_Get_File_To_File(
                                handle,
                                id.numericID,
                                path,
                                { sent, total, context in
                                    guard let context else { return 0 }
                                    let progress = Unmanaged<MTPTransferProgress>
                                        .fromOpaque(context)
                                        .takeUnretainedValue()
                                    progress.report(sent: sent, total: total)
                                    // A non-zero result asks libmtp to abort.
                                    return progress.isCancelled ? 1 : 0
                                },
                                Unmanaged.passUnretained(progress).toOpaque()
                            )
                        }
                    }
                    guard result == 0 else {
                        // A device that honors the abort reports a generic
                        // failure; report the user's intent instead.
                        if progress?.isCancelled == true {
                            throw CancellationError()
                        }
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

    func thumbnail(for id: MTPItemID) async throws -> Data? {
        guard id.kind == .object, thumbnailSupport.isEnabled else { return nil }

        try await ensureAddressable(id)
        let data = try await session.perform { handle in
            var pointer: UnsafeMutablePointer<UInt8>?
            var size: UInt32 = 0
            let result = LIBMTP_Get_Thumbnail(handle, id.numericID, &pointer, &size)
            guard result == 0, let pointer, size > 0 else {
                // A device without an embedded thumbnail for this object is
                // normal, not a session failure. Returning nil rather than
                // throwing keeps the MTP session open.
                LIBMTP_Clear_Errorstack(handle)
                if let pointer { free(pointer) }
                return Data?.none
            }
            defer { free(pointer) }
            return Data(bytes: pointer, count: Int(size))
        }

        if data == nil {
            // Some responders do not implement GetThumb at all. Stop paying a
            // USB round trip per item once that is clear.
            if thumbnailSupport.recordFailure() {
                Self.logger.notice("Device does not provide MTP thumbnails; disabling thumbnail requests")
            }
        } else {
            thumbnailSupport.recordSuccess()
        }
        return data
    }

    private static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000)
    }

    private static func makeItem(from file: LIBMTP_file_t) -> MTPItem {
        let parentID: MTPItemID = if file.parent_id == 0 || file.parent_id == UInt32.max {
            MTPItemID(storageID: file.storage_id)
        } else {
            MTPItemID(objectID: file.parent_id)
        }
        let name = file.filename.map { String(cString: $0) }
            ?? "Object \(file.item_id)"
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

    init(device: MTPDeviceDescriptor) {
        self.device = device
    }

    func perform<Output: Sendable>(
        _ operation: @escaping @Sendable (UnsafeMutablePointer<LIBMTP_mtpdevice_t>) throws -> Output
    ) async throws -> Output {
        try await MTPUSBExecutor.shared.perform { [device] in
            let handle = try MTPDeviceHandleRegistry.shared.handle(for: device)
            // A failed operation must not close the handle. Releasing it makes
            // every later open in this process return a session whose requests
            // all fail, so one transient error would break the extension until
            // the system happened to relaunch it.
            return try operation(handle)
        }
    }
}

/// Owns one libmtp handle per device for the lifetime of the process.
///
/// `LIBMTP_Release_Device` followed by a reopen inside the same process yields
/// a handle that accepts commands but fails every metadata, thumbnail, and
/// content request. Measured on a Pixel 6a: the first session succeeds and
/// every session after a release fails, whether or not the raw device list is
/// re-detected. So the handle is opened once and deliberately never released;
/// the system reclaims it when it tears down the extension process.
private final class MTPDeviceHandleRegistry: @unchecked Sendable {
    static let shared = MTPDeviceHandleRegistry()

    private var handlesByDeviceID: [String: UnsafeMutablePointer<LIBMTP_mtpdevice_t>] = [:]
    /// Containers listed in this device's session. Tracked here rather than on
    /// the backend because it describes responder state tied to the handle,
    /// which outlives any one extension instance.
    private var listedContainersByDeviceID: [String: Set<MTPItemID>] = [:]

    private init() {}

    func hasListed(_ container: MTPItemID, forDevice deviceID: String) -> Bool {
        listedContainersByDeviceID[deviceID]?.contains(container) ?? false
    }

    func markListed(_ container: MTPItemID, forDevice deviceID: String) {
        listedContainersByDeviceID[deviceID, default: []].insert(container)
    }

    /// Must be called on the USB executor queue, which serializes all access.
    func handle(
        for device: MTPDeviceDescriptor
    ) throws -> UnsafeMutablePointer<LIBMTP_mtpdevice_t> {
        if let existing = handlesByDeviceID[device.stableID] {
            return existing
        }
        let handle = try LibMTPBackend.openDevice(matching: device)
        handlesByDeviceID[device.stableID] = handle
        listedContainersByDeviceID[device.stableID] = []
        warmUp(handle, device: device)
        return handle
    }

    private func warmUp(
        _ handle: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        device: MTPDeviceDescriptor
    ) {
        // Some Android responders reject a nested GetObjectHandles request as
        // the first operation of a fresh uncached session.
        for storage in device.storages {
            var handles: UnsafeMutablePointer<UInt32>?
            let count = LIBMTP_Get_Children(
                handle,
                storage.id,
                UInt32.max,
                &handles
            )
            if count > 0, let handles {
                free(handles)
            }
            if count >= 0 {
                markListed(MTPItemID(storageID: storage.id), forDevice: device.stableID)
            }
            LIBMTP_Clear_Errorstack(handle)
        }
    }
}

/// Whether the version-pinned bulk-property shim may still be used for this
/// device. It is switched off for the rest of the session as soon as its
/// results fail verification.
private final class MTPBulkMetadataSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true

    var isEnabled: Bool { lock.withLock { enabled } }

    func disable() { lock.withLock { enabled = false } }
}

/// Tracks whether asking this device for MTP thumbnails is still worthwhile.
/// A responder that does not implement GetThumb would otherwise cost one USB
/// round trip per item forever.
private final class MTPThumbnailSupport: @unchecked Sendable {
    private static let failuresBeforeDisabling = 8
    private static let retryInterval: TimeInterval = 60

    private let lock = NSLock()
    private var consecutiveFailures = 0
    private var disabledUntil: Date?

    /// Backing off is deliberately temporary. A phone that has just woken, or a
    /// run of objects that genuinely have no preview, must not cost thumbnails
    /// for the rest of the session.
    var isEnabled: Bool {
        lock.withLock {
            guard let disabledUntil else { return true }
            guard Date() >= disabledUntil else { return false }
            self.disabledUntil = nil
            consecutiveFailures = 0
            return true
        }
    }

    /// Returns `true` the first time this backs off.
    func recordFailure() -> Bool {
        lock.withLock {
            guard disabledUntil == nil else { return false }
            consecutiveFailures += 1
            guard consecutiveFailures >= Self.failuresBeforeDisabling else { return false }
            disabledUntil = Date().addingTimeInterval(Self.retryInterval)
            return true
        }
    }

    func recordSuccess() {
        lock.withLock { consecutiveFailures = 0 }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private final class MTPChildHandleCache: @unchecked Sendable {
    private let lock = NSLock()
    private var handlesByContainer: [MTPItemID: [UInt32]] = [:]

    func handles(for container: MTPItemID) -> [UInt32]? {
        lock.withLock { handlesByContainer[container] }
    }

    func store(_ handles: [UInt32], for container: MTPItemID) {
        lock.withLock {
            handlesByContainer[container] = handles
        }
    }

    func removeAll() {
        lock.withLock {
            handlesByContainer.removeAll()
        }
    }
}

private final class MTPFolderSnapshotCache: @unchecked Sendable {
    private let lock = NSLock()
    private var itemsByFolder: [MTPItemID: [MTPItem]] = [:]

    func items(for folder: MTPItemID) -> [MTPItem]? {
        lock.withLock { itemsByFolder[folder] }
    }

    func store(_ items: [MTPItem], for folder: MTPItemID) {
        lock.withLock { itemsByFolder[folder] = items }
    }

    func remove(for folder: MTPItemID) {
        _ = lock.withLock { itemsByFolder.removeValue(forKey: folder) }
    }

    func removeAll() {
        lock.withLock { itemsByFolder.removeAll() }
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
        // One MTP session per device means every operation shares this queue. A
        // slow transfer therefore leaves interactive requests waiting behind it,
        // so a cancelled request must not still claim its turn on USB when the
        // queue finally reaches it.
        let state = CancellationState()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !state.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Swift.Result { try operation() })
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private final class CancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }

        func cancel() { lock.withLock { cancelled = true } }
    }
}


struct UnavailableMTPBackend: MTPBackend, Sendable {
    let detail: String

    func cachedItem(for id: MTPItemID) -> MTPItem? { nil }
    func rootItems() async throws -> [MTPItem] { throw error }
    func workingSetItems() async throws -> [MTPItem] { throw error }
    func children(of itemID: MTPItemID) async throws -> [MTPItem] { throw error }
    func item(for id: MTPItemID) async throws -> MTPItem { throw error }
    func fetchContents(
        of id: MTPItemID,
        to destination: URL,
        progress: MTPTransferProgress?
    ) async throws { throw error }

    private var error: MTPBackendError { .deviceUnavailable(detail) }
}
