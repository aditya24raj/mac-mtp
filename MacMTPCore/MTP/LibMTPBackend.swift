import CLibMTP
import Darwin
import Dispatch
import Foundation

final class LibMTPBackend: MTPReadOnlyBackend, @unchecked Sendable {
    // Not private: the bulk-metadata half of this class lives in
    // LibMTPBulkMetadata.swift and logs, reads, and decides through these.
    static let logger = FSKitLog.backend
    /// `LIBMTP_FILES_AND_FOLDERS_ROOT`, used when listing a storage root.
    private static let rootParentSentinel = UInt32.max

    private let cache: MTPMetadataCache
    private let listings = MTPFolderCache()
    let bulkMetadata = MTPBulkMetadataSupport()
    let session: MTPDeviceSession
    private let storageIDs: Set<UInt32>

    init(device: MTPDeviceDescriptor, metadataSnapshotURL: URL) {
        session = MTPDeviceSession(device: device)
        storageIDs = Set(device.storages.map(\.id))
        cache = MTPMetadataCache(
            rootItems: device.storages.map {
                MTPItem(
                    storageID: $0.id,
                    name: $0.name
                )
            },
            snapshotURL: metadataSnapshotURL
        )
    }

    func invalidate(deviceDisconnected: Bool) {
        session.invalidate(discardingHandle: deviceDisconnected)
        // Only in-memory browse state is dropped. The MTP handle stays open for
        // the life of the process; see MTPDeviceSession.
        listings.removeAll()
    }

    func rootItems() async throws -> [MTPItem] {
        cache.rootItems()
    }

    func directorySnapshot(of itemID: MTPItemID) async throws -> [MTPItem] {
        // The backend owns freshness and coalesces overlapping reads. Asking
        // for refresh does not force USB when the cached listing is still
        // inside the freshness window.
        let snapshot = try await listing(of: itemID, refresh: true)
        if snapshot.isComplete { cache.flush() }
        return snapshot.items
    }

    func item(for id: MTPItemID) async throws -> MTPItem {
        if let cached = cache.item(for: id) {
            return cached
        }
        guard let parent = id.parent, let name = id.name else {
            throw MTPBackendError.itemNotFound(id)
        }
        guard let item = try await listing(of: parent).items.first(where: { $0.name == name })
        else {
            throw MTPBackendError.itemNotFound(id)
        }
        return item
    }

    func readContents(
        of id: MTPItemID,
        offset: UInt64,
        length: Int
    ) async throws -> Data {
        let requestedItem = try await item(for: id)
        guard requestedItem.kind == .file else {
            throw MTPBackendError.contentsUnavailable(id)
        }
        guard length > 0, offset < (requestedItem.size ?? 0) else { return Data() }

        let remaining = (requestedItem.size ?? 0) - offset
        let requestedLength = UInt32(
            min(UInt64(length), remaining, UInt64(UInt32.max))
        )
        let handle = try await resolveVerifiedHandle(for: id, expecting: requestedItem)

        return try await session.perform { device in
            var bytes: UnsafeMutablePointer<UInt8>?
            var received: UInt32 = 0
            let result = LIBMTP_GetPartialObject(
                device,
                handle,
                offset,
                requestedLength,
                &bytes,
                &received
            )
            guard result == 0, received <= requestedLength else {
                if let bytes { LIBMTP_FreeMemory(bytes) }
                throw MTPBackendError.operationFailed(
                    MTPDeviceSession.errorDetail(from: device)
                        ?? "libmtp could not read a range from \(id)."
                )
            }
            guard let bytes, received > 0 else {
                if let bytes { LIBMTP_FreeMemory(bytes) }
                return Data()
            }
            defer { LIBMTP_FreeMemory(bytes) }
            return Data(bytes: bytes, count: Int(received))
        }
    }

    // MARK: - Listing and handle resolution

    /// Lists a container, caching the result for this session.
    ///
    /// Listing is also how handles are discovered, and this responder refuses
    /// to serve a folder whose ancestors it has not listed in the current
    /// session. Both fall out of resolving the parent chain here, so the cache
    /// being warm is exactly the condition under which skipping the device is
    /// safe.
    private func listing(
        of folderID: MTPItemID,
        refresh: Bool = false,
        lane: MTPUSBScheduler.Lane = .interactive
    ) async throws -> MTPDirectoryListing {
        if let cached = listings.listing(for: folderID),
           !refresh || cached.age < MTPTuning.listingFreshnessWindow {
            return cached
        }

        // Finder issues overlapping enumerations of the same folder, and each
        // one used to run its own listing and bulk query. Measured on a
        // 1916-item folder: three concurrent reads of the same contents. Share
        // one read instead; a request that joins an in-flight read is by
        // definition getting fresh data.
        let (task, isOwner) = listings.read(of: folderID) { [weak self] in
            Task {
                guard let self else { throw MTPBackendError.itemNotFound(folderID) }
                return try await self.performListing(of: folderID, lane: lane)
            }
        }
        defer { if isOwner { listings.finishRead(of: folderID) } }
        return try await task.value
    }

    private func performListing(
        of folderID: MTPItemID,
        lane: MTPUSBScheduler.Lane = .interactive
    ) async throws -> MTPDirectoryListing {
        guard folderID.kind == .storage || storageIDs.contains(folderID.storageID) else {
            throw MTPBackendError.itemNotFound(folderID)
        }
        if let container = cache.item(for: folderID), !container.kind.isContainer {
            throw MTPBackendError.notAContainer(folderID)
        }

        let folderHandle: UInt32
        if folderID.kind == .storage {
            folderHandle = Self.rootParentSentinel
        } else if let resolved = try await resolveHandle(for: folderID) {
            folderHandle = resolved
        } else {
            throw MTPBackendError.itemNotFound(folderID)
        }

        let listingStart = DispatchTime.now()
        let storageID = folderID.storageID
        let handles = try await session.perform(lane: lane) { device in
            try Self.childHandles(
                storageID: storageID,
                parentHandle: folderHandle,
                device: device
            )
        }
        Self.logger.info(
            "Listed \(handles.count) child handles in \(DispatchTime.millisecondsSince(listingStart)) ms"
        )

        var items: [MTPItem]
        var handlesByName: [String: UInt32] = [:]
        // Whether this read accounted for every handle the folder reported.
        // Only a complete read may be used to conclude that something is gone.
        var isComplete: Bool

        if let bulk = try await bulkListing(
            folderID: folderID,
            folderHandle: folderHandle,
            handles: handles,
            lane: lane
        ) {
            items = bulk.items
            handlesByName = bulk.handlesByName
            isComplete = bulk.isComplete
        } else {
            let perItemStart = DispatchTime.now()
            let read = try await session.perform(lane: lane) { device in
                Self.perObjectItems(
                    handles: handles,
                    folderID: folderID,
                    device: device
                )
            }
            Self.logger.info(
                "Read \(read.items.count) items with per-object metadata in \(DispatchTime.millisecondsSince(perItemStart)) ms"
            )
            items = read.items
            handlesByName = read.handlesByName
            isComplete = read.isComplete
        }

        items.sort(by: MTPItem.precedesInFolderListing)
        let listing = MTPDirectoryListing(
            items: items,
            handlesByName: handlesByName,
            isComplete: isComplete
        )
        listings.store(listing, for: folderID)
        if !items.isEmpty {
            cache.merge(items)
        }
        return listing
    }

    /// The current handle for an item, discovered by listing its parent.
    private func resolveHandle(for id: MTPItemID) async throws -> UInt32? {
        guard let parent = id.parent, let name = id.name else { return nil }
        return try await listing(of: parent).handlesByName[name]
    }

    /// Resolves a handle and confirms it still names the expected item,
    /// re-listing the parent once if it does not.
    private func resolveVerifiedHandle(
        for id: MTPItemID,
        expecting expected: MTPItem
    ) async throws -> UInt32 {
        for attempt in 0..<2 {
            guard let handle = try await resolveHandle(for: id) else {
                if attempt == 0, let parent = id.parent {
                    listings.remove(parent)
                    continue
                }
                throw MTPBackendError.itemNotFound(id)
            }

            let matches = try await session.perform { device -> Bool in
                guard let file = LIBMTP_Get_Filemetadata(device, handle) else {
                    LIBMTP_Clear_Errorstack(device)
                    return false
                }
                defer { LIBMTP_destroy_file_t(file) }
                let name = file.pointee.filename.map { String(cString: $0) }
                guard name == expected.name else { return false }
                guard let expectedSize = expected.size else { return true }
                return file.pointee.filesize == expectedSize
            }
            if matches {
                return handle
            }

            Self.logger.notice(
                "Handle \(handle) no longer names the expected item; re-listing its folder"
            )
            if let parent = id.parent {
                listings.remove(parent)
            }
        }
        throw MTPBackendError.itemNotFound(id)
    }

    // MARK: - Device reads

    private static func childHandles(
        storageID: UInt32,
        parentHandle: UInt32,
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) throws -> [UInt32] {
        var pointer: UnsafeMutablePointer<UInt32>?
        let count = LIBMTP_Get_Children(device, storageID, parentHandle, &pointer)
        guard count >= 0 else {
            throw MTPBackendError.operationFailed(
                MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not list child object identifiers."
            )
        }
        guard count > 0, let pointer else { return [] }
        defer { free(pointer) }
        return Array(UnsafeBufferPointer(start: pointer, count: Int(count)))
    }

    private static func perObjectItems(
        handles: [UInt32],
        folderID: MTPItemID,
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> (items: [MTPItem], handlesByName: [String: UInt32], isComplete: Bool) {
        var items: [MTPItem] = []
        var handlesByName: [String: UInt32] = [:]
        var consecutiveFailures = 0
        // Any handle whose metadata could not be read leaves an object this
        // listing cannot describe. Isolated ones are skipped and the read goes
        // on, but the result is no longer a complete account of the folder, and
        // concluding from it that something was deleted would be guessing.
        var readEveryHandle = true

        for objectID in handles {
            guard let file = LIBMTP_Get_Filemetadata(device, objectID) else {
                consecutiveFailures += 1
                readEveryHandle = false
                LIBMTP_Clear_Errorstack(device)
                // Android can briefly return handles for objects that were
                // deleted or are being rewritten. Skip isolated failures, but
                // stop reading once the session itself looks unhealthy.
                if consecutiveFailures >= 3 { break }
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }
            consecutiveFailures = 0

            guard let item = makeItem(from: file.pointee, in: folderID) else { continue }
            items.append(item)
            handlesByName[item.name] = objectID
        }
        return (items, handlesByName, readEveryHandle)
    }

    private static func makeItem(from file: LIBMTP_file_t, in folderID: MTPItemID) -> MTPItem? {
        guard let name = file.filename.map({ String(cString: $0) }), !name.isEmpty else {
            return nil
        }
        let isFolder = file.filetype == LIBMTP_FILETYPE_FOLDER

        return MTPItem(
            id: folderID.appending(name),
            kind: isFolder ? .folder : .file,
            size: isFolder ? nil : file.filesize,
            modificationDate: file.modificationdate > 0
                ? Date(timeIntervalSince1970: TimeInterval(file.modificationdate))
                : nil
        )
    }
}

