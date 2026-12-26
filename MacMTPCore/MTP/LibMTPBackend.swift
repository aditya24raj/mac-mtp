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
        switch snapshot.coverage {
        case .complete:
            // Finishing a folder is the point where losing this metadata would
            // cost a later process a fresh traversal of that part of the
            // device. Only a complete read earns that.
            cache.flush()
        case .undescribedObjects(let count):
            Self.logger.notice(
                "Serving \(itemID) without \(count) object(s) no metadata read could describe"
            )
        case .abandoned(let described, let reported):
            Self.logger.error(
                """
                Refusing an abandoned listing of \(itemID): \
                described \(described) of \(reported) reported object(s)
                """
            )
        }
        // Serving a generation that cannot account for the folder would tell
        // FSKit it holds exactly these items, and a read that stopped early has
        // no idea how many more there are. Reporting the failure leaves the
        // folder retryable instead of hiding the rest of the phone's files
        // behind a fragment that looks complete.
        guard snapshot.coverage.isEnumerable else {
            throw MTPBackendError.incompleteListing(itemID)
        }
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

        for attempt in 0..<2 {
            guard let handle = try await resolveHandle(for: id) else {
                if attempt == 0, let parent = id.parent {
                    listings.remove(parent)
                    continue
                }
                throw MTPBackendError.itemNotFound(id)
            }
            if let data = try await readRange(
                of: requestedItem, handle: handle, offset: offset, length: requestedLength
            ) {
                return data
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

    /// Reads one range, or returns nil if the handle no longer names `item`.
    ///
    /// The check and the read share one turn on the USB queue. macOS queues
    /// many ranges of a file at once, so a check made in its own turn was
    /// repeated by every one of them and was old before its read ran.
    private func readRange(
        of item: MTPItem,
        handle: UInt32,
        offset: UInt64,
        length: UInt32
    ) async throws -> Data? {
        let queued = DispatchTime.now()
        return try await session.perform(in: .fileRead) { [listings] device in
            let started = DispatchTime.now()
            // A reassigned handle most likely shows up as an error or a short
            // range; either one discards the trust and falls through to a
            // check and a second read.
            if listings.verifiedHandle(for: item) == handle {
                let data = try? Self.partialObject(
                    handle: handle, id: item.id, offset: offset, length: length, device: device
                )
                if let data, data.count == Int(length) {
                    Self.logRead(data, offset, length, queued, started, checked: nil)
                    return data
                }
                listings.forgetVerifiedHandle(for: item.id)
                Self.logger.notice("A read from a recently verified handle failed; checking it again")
            }

            let checkedAt = ContinuousClock.now
            guard Self.handle(handle, stillNames: item, device: device) else { return nil }
            listings.recordVerified(handle, for: item, at: checkedAt)
            let checked = DispatchTime.now()
            let data = try Self.partialObject(
                handle: handle, id: item.id, offset: offset, length: length, device: device
            )
            Self.logRead(data, offset, length, queued, started, checked: checked)
            return data
        }
    }

    /// `checked` is when the handle check finished, or nil if a recent one was
    /// reused.
    private static func logRead(
        _ data: Data,
        _ offset: UInt64,
        _ length: UInt32,
        _ queued: DispatchTime,
        _ started: DispatchTime,
        checked: DispatchTime?
    ) {
        let finished = DispatchTime.now()
        FSKitLog.fetch.debug(
            """
            read offset=\(offset) requested=\(length) received=\(data.count) \
            reused=\(checked == nil) \
            verify=\((checked ?? started).milliseconds(since: started))ms \
            wait=\(started.milliseconds(since: queued))ms \
            usb=\(finished.milliseconds(since: checked ?? started))ms
            """
        )
    }

    private static func handle(
        _ handle: UInt32,
        stillNames item: MTPItem,
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> Bool {
        guard let file = LIBMTP_Get_Filemetadata(device, handle) else {
            LIBMTP_Clear_Errorstack(device)
            return false
        }
        defer { LIBMTP_destroy_file_t(file) }
        guard file.pointee.filename.map({ String(cString: $0) }) == item.name else { return false }
        return item.size == nil || file.pointee.filesize == item.size
    }

    private static func partialObject(
        handle: UInt32,
        id: MTPItemID,
        offset: UInt64,
        length: UInt32,
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) throws -> Data {
        var bytes: UnsafeMutablePointer<UInt8>?
        var received: UInt32 = 0
        let result = LIBMTP_GetPartialObject(device, handle, offset, length, &bytes, &received)
        defer { if let bytes { LIBMTP_FreeMemory(bytes) } }
        guard result == 0, received <= length else {
            throw MTPBackendError.operationFailed(
                MTPDeviceSession.errorDetail(from: device)
                    ?? "libmtp could not read a range from \(id)."
            )
        }
        guard let bytes, received > 0 else { return Data() }
        return Data(bytes: bytes, count: Int(received))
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
        refresh: Bool = false
    ) async throws -> MTPDirectoryListing {
        // An incomplete generation never satisfies a request for fresh data:
        // it is retained because the handles it did find stay valid for
        // resolution, not because it can answer for the folder. Handle
        // resolution is content with it; an enumeration asks for refresh and
        // so goes back to the device. That costs such a folder its freshness
        // window, which is the point — the alternative is repeating a listing
        // already known to be missing objects for the next minute.
        if let cached = listings.listing(for: folderID),
           !refresh || (cached.isComplete && cached.age < MTPTuning.listingFreshnessWindow) {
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
                return try await self.performListing(of: folderID)
            }
        }
        defer { if isOwner { listings.finishRead(of: folderID) } }
        return try await task.value
    }

    private func performListing(
        of folderID: MTPItemID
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
        let handles = try await session.perform { device in
            try Self.childHandles(
                storageID: storageID,
                parentHandle: folderHandle,
                device: device
            )
        }
        Self.logger.info(
            "Listed \(handles.count) child handles in \(DispatchTime.millisecondsSince(listingStart)) ms"
        )

        var read: FolderRead
        if let bulk = try await bulkListing(
            folderID: folderID,
            folderHandle: folderHandle,
            handles: handles
        ) {
            read = bulk
        } else {
            let perItemStart = DispatchTime.now()
            read = try await session.perform { device in
                Self.perObjectItems(
                    handles: handles,
                    folderID: folderID,
                    device: device
                )
            }
            Self.logger.info(
                "Read \(read.items.count) items with per-object metadata in \(DispatchTime.millisecondsSince(perItemStart)) ms"
            )
        }
        // A read that gave up part-way is not retried object by object: that is
        // exactly the work it stopped to avoid, and a session unhealthy enough
        // to abandon a folder will not answer a few thousand more requests.
        if read.attemptedEveryHandle, !read.undescribedHandles.isEmpty {
            read = try await describingAgain(read, folderID: folderID)
        }

        var items = read.items
        items.sort(by: MTPItem.precedesInFolderListing)
        let listing = MTPDirectoryListing(
            items: items,
            handlesByName: read.handlesByName,
            coverage: read.coverage(reportedCount: handles.count)
        )
        listings.store(listing, for: folderID)
        if !items.isEmpty {
            cache.merge(items)
        }
        return listing
    }

    /// Reads the handles a first pass could not describe once more, on their
    /// own.
    ///
    /// A metadata read usually fails because the object was deleted or was
    /// being rewritten while the folder was listed, and both of those clear up.
    /// Retrying just the failures costs one round trip each, and it is what
    /// keeps an ordinary hiccup from becoming a folder the user cannot open.
    ///
    /// Entries recovered here carry a modification date where the bulk path
    /// deliberately leaves one out, so a folder that needed this read can hold
    /// a few items with dates among many without. Finder shows both, and the
    /// alternative is dropping the objects entirely.
    private func describingAgain(
        _ read: FolderRead,
        folderID: MTPItemID
    ) async throws -> FolderRead {
        let pending = read.undescribedHandles
        let retry = try await session.perform { device in
            Self.perObjectItems(handles: pending, folderID: folderID, device: device)
        }

        var result = read
        result.items.append(contentsOf: retry.items)
        result.handlesByName.merge(retry.handlesByName) { _, retried in retried }
        // The retry stopping early leaves only the handles it skipped
        // undescribed, and those it already reports. The first pass still
        // reached every handle, which is what the folder's coverage turns on.
        result.undescribedHandles = retry.undescribedHandles
        Self.logger.notice(
            """
            Re-read \(pending.count) undescribed object(s) in \(folderID); \
            \(retry.undescribedHandles.count) still cannot be described
            """
        )
        return result
    }

    /// The current handle for an item, discovered by listing its parent.
    private func resolveHandle(for id: MTPItemID) async throws -> UInt32? {
        guard let parent = id.parent, let name = id.name else { return nil }
        return try await listing(of: parent).handlesByName[name]
    }

    // MARK: - Folder reads

    /// One device read of a folder's children.
    ///
    /// Not private: the bulk path in LibMTPBulkMetadata.swift produces one of
    /// these too, and `performListing` treats both the same afterwards.
    struct FolderRead {
        var items: [MTPItem] = []
        var handlesByName: [String: UInt32] = [:]
        /// Reported handles this read could not describe. Each one is an object
        /// the folder claims to hold and that this listing cannot name, so a
        /// listing served without them is a folder missing real files.
        var undescribedHandles: [UInt32] = []
        /// False when the read gave up before asking about every reported
        /// handle, which is what makes the size of the omission unknown rather
        /// than merely non-zero.
        var attemptedEveryHandle = true

        func coverage(reportedCount: Int) -> MTPListingCoverage {
            .of(
                undescribedCount: undescribedHandles.count,
                describedCount: items.count,
                reportedCount: reportedCount,
                attemptedEveryHandle: attemptedEveryHandle
            )
        }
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
    ) -> FolderRead {
        var read = FolderRead()
        var consecutiveFailures = 0

        for (index, objectID) in handles.enumerated() {
            guard let file = LIBMTP_Get_Filemetadata(device, objectID) else {
                consecutiveFailures += 1
                read.undescribedHandles.append(objectID)
                LIBMTP_Clear_Errorstack(device)
                // Android can briefly return handles for objects that were
                // deleted or are being rewritten. Skip isolated failures, but
                // stop reading once the session itself looks unhealthy. The
                // handles left behind are recorded rather than forgotten: this
                // read cannot say anything about objects it never asked for.
                if consecutiveFailures >= 3 {
                    read.attemptedEveryHandle = false
                    read.undescribedHandles.append(contentsOf: handles[(index + 1)...])
                    break
                }
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }
            consecutiveFailures = 0

            // An object whose name a file system cannot carry is not something
            // a later read could rescue, so it is dropped rather than left
            // pending: retrying it would cost a round trip per listing forever
            // and still have nothing to show.
            guard let item = makeItem(from: file.pointee, in: folderID) else { continue }
            read.items.append(item)
            read.handlesByName[item.name] = objectID
        }
        return read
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

