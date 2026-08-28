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
    /// The parent handle MTP uses for objects sitting directly in a storage.
    private static let rootParentHandle = UInt32.max

    private let cache: MTPMetadataCache
    private let listings = MTPFolderCache()
    private let bulkMetadata = MTPBulkMetadataSupport()
    private let thumbnailPolicy = MTPThumbnailPolicy()
    private let session: MTPDeviceSession
    private let storageIDs: Set<UInt32>
    private let storageRoots: [UInt32: MTPItemID]
    private let eventReader: LibMTPEventReader
    private let eventPumpQueue = DispatchQueue(
        label: "dev.macmtp.prototype.device-events"
    )
    private let eventLock = NSLock()
    private let retryPolicy = MTPRefreshRetryPolicy()
    private var changeHandler: (@Sendable (Set<MTPItemID>) -> Void)?
    private var eventPump: DispatchSourceTimer?
    private var isPollingEvents = false
    private var pollCount = 0

    init(device: MTPDeviceDescriptor, metadataSnapshotURL: URL) {
        session = MTPDeviceSession(device: device)
        storageIDs = Set(device.storages.map(\.id))
        storageRoots = Dictionary(
            device.storages.map { ($0.id, MTPItemID(storageID: $0.id)) },
            uniquingKeysWith: { first, _ in first }
        )
        eventReader = LibMTPEventReaderRegistry.shared.reader(for: device.stableID)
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
        eventLock.withLock {
            eventPump?.cancel()
            eventPump = nil
            changeHandler = nil
        }
        retryPolicy.removeAll()
        // The event reader is deliberately left alone: it belongs to the
        // device handle rather than to this instance, and another instance in
        // this process may already be using it.
        // Only in-memory browse state is dropped. The MTP handle stays open for
        // the life of the process; see MTPDeviceSession.
        listings.removeAll()
    }

    // MARK: - Changes the device makes itself

    func observeChanges(_ handler: @escaping @Sendable (Set<MTPItemID>) -> Void) {
        let shouldStart: Bool = eventLock.withLock {
            changeHandler = handler
            guard eventPump == nil else { return false }
            let timer = DispatchSource.makeTimerSource(queue: eventPumpQueue)
            timer.schedule(
                deadline: .now() + MTPTuning.eventPollInterval,
                repeating: MTPTuning.eventPollInterval
            )
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                Task { await self.collectDeviceEvents() }
            }
            eventPump = timer
            return true
        }
        guard shouldStart else { return }
        eventLock.withLock { eventPump }?.resume()
        Self.logger.info("Listening for device events every \(MTPTuning.eventPollInterval, privacy: .public) s")
    }

    /// Collects whatever the device has said since the last tick.
    ///
    /// A tick that finds the queue busy — behind a download, most likely — is
    /// skipped rather than queued. Ticks are identical, so a backlog of them
    /// would only ask the same question repeatedly once the queue drained.
    private func collectDeviceEvents() async {
        let shouldRun: Bool = eventLock.withLock {
            guard !isPollingEvents, changeHandler != nil else { return false }
            isPollingEvents = true
            return true
        }
        guard shouldRun else { return }
        defer { eventLock.withLock { isPollingEvents = false } }

        do {
            // One hop rather than two: a second `perform` would wait for
            // whatever is in flight all over again, and with a folder re-read
            // in front of it that is seconds, paid twice, for one tick.
            //
            // Deferrable, and that was measured rather than assumed — see
            // Docs/Measurements.md#event-poll-lane.
            // Which handles a cached listing can already name. Gathered out
            // here so the block below can tell, without a lock, whether an
            // added object needs the device walked for its parent.
            let knownFolderHandles = Set(
                listings.handleSnapshots().flatMap(\.handlesByName.values)
            )
            let storageRoots = self.storageRoots
            let collected = try await session.perform(lane: .deferrable) {
                [eventReader] device -> CollectedEvents in
                eventReader.arm(device)
                eventReader.pump()
                let batch = eventReader.drain()
                guard !batch.isEmpty else {
                    return CollectedEvents(batch: batch, added: [], tooMany: false)
                }
                let handles: [UInt32] = batch.events.compactMap {
                    if case .objectAdded(let handle) = $0 { handle } else { nil }
                }
                guard handles.count <= MTPTuning.maximumAttributedAdditions else {
                    return CollectedEvents(batch: batch, added: [], tooMany: true)
                }
                return CollectedEvents(
                    batch: batch,
                    added: Self.metadata(
                        for: handles,
                        on: device,
                        knownFolderHandles: knownFolderHandles,
                        storageRoots: storageRoots
                    ),
                    tooMany: false
                )
            }
            if !collected.batch.isEmpty {
                accumulate(collected)
            }
            reportHealthPeriodically()
        } catch {
            // Nothing is waiting on this and the next tick asks again, so a
            // failure here is not worth more than a line.
            Self.logger.debug(
                "Could not collect device events: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Turns a batch of events into the folders they invalidate and holds them
    /// until the device stops talking.
    /// One tick's worth of events, already attributed against the device.
    private struct CollectedEvents: Sendable {
        let batch: MTPDeviceEventQueue.Batch
        /// Where the device says each new object went. Empty when there was
        /// nothing to attribute, or when there was too much.
        let added: [MTPAddedObject]
        /// More additions than are worth asking about one at a time.
        let tooMany: Bool

        /// Whether the individual handles can still be trusted to describe the
        /// whole change.
        var isItemised: Bool { !batch.overflowed && !tooMany }
    }

    private func accumulate(_ collected: CollectedEvents) {
        let batch = collected.batch
        var removed: [UInt32] = []
        var storageChanged = false
        for event in batch.events {
            switch event {
            case .objectRemoved(let handle):
                removed.append(handle)
            case .storageChanged:
                storageChanged = true
            case .objectAdded:
                // Already attributed on the device, in `collected.added`: a new
                // object is in no listing, so only the device can say where it
                // went. One added and withdrawn again before we looked — which
                // is what a camera's pending file becomes — simply does not
                // resolve, and is dropped rather than guessed at.
                break
            }
        }

        // Logged in full because what a responder actually sends is the thing
        // this feature is built on, and it is not documented anywhere: the only
        // way to know why a folder was re-read is to see what the phone said.
        let described = batch.events.map(Self.describe).joined(separator: ", ")
        Self.logger.info(
            "Device sent \(batch.events.count, privacy: .public) event(s): \(described, privacy: .public)"
        )

        let snapshots = listings.handleSnapshots()
        var folders: Set<MTPItemID>

        if collected.isItemised {
            folders = MTPEventFolderResolution.foldersToRefresh(
                added: collected.added,
                removed: removed,
                storageChanged: storageChanged,
                snapshots: snapshots,
                storageRoots: storageRoots
            )
        } else {
            // Too many changes to attribute one by one, so every folder that
            // has been read is suspect. This is the case where somebody dropped
            // a pile of files onto the phone from elsewhere.
            folders = Set(snapshots.map(\.folder))
            Self.logger.notice(
                "Too many device events to attribute; re-reading \(folders.count, privacy: .public) cached folder(s)"
            )
        }

        guard !folders.isEmpty else { return }
        announce(folders, reason: "Device changed")
    }

    /// Marks folders stale and tells whoever is listening to re-read them.
    ///
    /// Every report renews the folder's retry budget and bumps its generation,
    /// which is what stops a retry scheduled by an earlier read from firing
    /// once a newer event has already asked for the same folder.
    private func announce(
        _ folders: Set<MTPItemID>,
        reason: String,
        allowsRetry: Bool = true
    ) {
        for folder in folders {
            listings.markStale(folder)
        }
        retryPolicy.report(folders, allowsRetry: allowsRetry)
        let handler = eventLock.withLock { changeHandler }
        let names = folders.map(\.rawValue).sorted().joined(separator: ", ")
        Self.logger.info(
            "\(reason, privacy: .public) \(folders.count, privacy: .public) folder(s): \(names, privacy: .public)"
        )
        handler?(folders)
    }

    /// Records what a device-driven re-read found, and gives the folder one
    /// more try when it found nothing.
    ///
    /// Called from `refreshListing`, which is the only place that knows the
    /// answer. A read that found something needs nothing further; a read that
    /// found nothing was almost certainly too early, since the device does not
    /// invent events.
    private func noteRefreshOutcome(of folder: MTPItemID, foundChanges: Bool) {
        guard let retryGeneration = retryPolicy.outcome(
            of: folder,
            foundChanges: foundChanges
        ) else { return }
        eventPumpQueue.asyncAfter(deadline: .now() + MTPTuning.eventRetryDelay) {
            [weak self] in
            self?.retryRefresh(of: folder, ifGenerationIs: retryGeneration)
        }
    }

    private func retryRefresh(of folder: MTPItemID, ifGenerationIs generation: Int) {
        let isCurrent = retryPolicy.isCurrent(folder, generation: generation)
        // Overtaken: a newer event has already asked for this folder, and its
        // read is either running or done. Retrying would be a third read of a
        // folder that has had two.
        guard isCurrent else { return }
        // `allowsRetry: false` is what terminates this. A retry that also finds
        // nothing must stop: renewing the budget here would re-read the folder
        // every few seconds for as long as the phone stayed plugged in, since
        // an empty read is exactly the condition that schedules a retry.
        announce(
            [folder],
            reason: "Retrying after an empty re-read of",
            allowsRetry: false
        )
    }

    /// Says out loud, about once a minute, that the poll is alive and whether
    /// a read is actually armed.
    ///
    /// Without this, a phone that is sending nothing and a channel that never
    /// opened produce identical logs — precisely the confusion that cost an
    /// afternoon: the extension was running, the MTP session was answering
    /// folder listings in 123 ms, and the reason no photo appeared was not
    /// visible anywhere.
    private func reportHealthPeriodically() {
        let shouldReport: Bool = eventLock.withLock {
            pollCount += 1
            return pollCount % MTPTuning.pollsPerHealthReport == 0
        }
        guard shouldReport else { return }
        let health = eventReader.health
        let polls = eventLock.withLock { pollCount }
        Self.logger.info(
            "Event poll alive: \(polls, privacy: .public) polls, armed=\(health.isArmed, privacy: .public), events=\(health.eventsSeen, privacy: .public), armFailures=\(health.armFailures, privacy: .public), lastArmResult=\(health.lastArmResult, privacy: .public)"
        )
    }

    private static func describe(_ event: MTPDeviceEvent) -> String {
        switch event {
        case .objectAdded(let handle): "added \(handle)"
        case .objectRemoved(let handle): "removed \(handle)"
        case .storageChanged: "storage changed"
        }
    }

    /// Asks the device where each new object went. Must run on the USB queue.
    ///
    /// When the parent handle is one a cached listing already knows, that is
    /// the whole answer and nothing more is asked. When it is not — which is
    /// every event after macOS restarts the extension under an open Finder
    /// window — the device is asked to name the chain instead. It will, even
    /// for a folder this session has never listed.
    private static func metadata(
        for handles: [UInt32],
        on device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        knownFolderHandles: Set<UInt32>,
        storageRoots: [UInt32: MTPItemID]
    ) -> [MTPAddedObject] {
        handles.compactMap { handle -> MTPAddedObject? in
            guard let file = LIBMTP_Get_Filemetadata(device, handle) else {
                LIBMTP_Clear_Errorstack(device)
                return nil
            }
            let parentHandle = file.pointee.parent_id
            let storageID = file.pointee.storage_id
            LIBMTP_destroy_file_t(file)

            let isKnown = parentHandle == MTPEventFolderResolution.rootParentHandle
                || knownFolderHandles.contains(parentHandle)
            let parentPath: MTPItemID? = isKnown
                ? nil
                : path(
                    ofFolder: parentHandle,
                    storageID: storageID,
                    on: device,
                    storageRoots: storageRoots
                )
            return MTPAddedObject(
                handle: handle,
                parentHandle: parentHandle,
                storageID: storageID,
                parentPath: parentPath
            )
        }
    }

    /// Walks a folder handle up to its storage root, building its identifier
    /// out of the names the device reports on the way.
    private static func path(
        ofFolder handle: UInt32,
        storageID: UInt32,
        on device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        storageRoots: [UInt32: MTPItemID]
    ) -> MTPItemID? {
        guard let root = storageRoots[storageID] else { return nil }
        var components: [String] = []
        var current = handle
        for _ in 0..<MTPTuning.maximumParentWalk {
            if current == MTPEventFolderResolution.rootParentHandle
                || current == rootParentHandle {
                return MTPItemID(
                    storageID: storageID,
                    components: root.components + components
                )
            }
            guard let file = LIBMTP_Get_Filemetadata(device, current) else {
                LIBMTP_Clear_Errorstack(device)
                return nil
            }
            let name = file.pointee.filename.map { String(cString: $0) }
            let parent = file.pointee.parent_id
            LIBMTP_destroy_file_t(file)
            guard let name, !name.isEmpty else { return nil }
            components.insert(name, at: 0)
            current = parent
        }
        return nil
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

    func childrenPage(
        of itemID: MTPItemID,
        offset: Int,
        limit: Int
    ) async throws -> MTPItemPage {
        // A folder that has been read once is served from that read even when
        // it has gone stale. Blocking a fresh enumeration on the device is the
        // wait this exists to avoid — photos taken while the phone stays
        // connected still have to show up, but they can arrive through the
        // change feed a moment later instead of holding a blank window open
        // for the length of a folder read.
        //
        // Continuation pages keep serving that same snapshot, so only the page
        // that starts an enumeration can report the debt.
        let snapshot = try await listing(of: itemID)
        let page = MTPItemPage(
            slicing: snapshot.items,
            offset: offset,
            limit: limit,
            isStale: offset == 0 && snapshot.age >= MTPTuning.listingFreshnessWindow
        )
        if page.nextOffset == nil {
            // The folder is now fully described, and losing that metadata would
            // cost a later `enumerator(for:)` its synchronous container lookup.
            cache.flush()
        }
        return page
    }

    func refreshListing(of itemID: MTPItemID) async throws -> MTPListingChanges {
        // After a restart there is no in-memory listing, but the durable
        // snapshot still describes what Finder was shown before this process
        // existed — which is exactly what a diff needs. Without this fallback a
        // device event that arrives before the folder has been re-enumerated
        // reads the folder, has nothing to compare it against, and reports no
        // change at all.
        let previousItems: [MTPItem]
        if let cached = listings.listing(for: itemID) {
            previousItems = cached.items
        } else {
            previousItems = cache.allItems().filter { $0.parentID == itemID }
        }
        let previous = previousItems.isEmpty
            ? nil
            : MTPDirectoryListing(items: previousItems, handlesByName: [:])
        // Deferrable because nobody is waiting on it: this corrects a folder
        // already on screen, and must not delay a folder someone just opened.
        let fresh = try await listing(of: itemID, refresh: true, lane: .deferrable)
        guard let previous else { return .none }

        let previousByID = Dictionary(
            previous.items.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        var changed: [MTPItem] = []
        var freshIDs: Set<MTPItemID> = []
        for item in fresh.items {
            freshIDs.insert(item.id)
            if previousByID[item.id] != item {
                changed.append(item)
            }
        }

        // An item may only be called deleted on the word of a read that
        // accounted for the whole folder. A read that gave up partway would
        // otherwise report its own missing tail as gone from the phone.
        var removed: [MTPItemID] = []
        if fresh.isComplete {
            removed = previous.items.map(\.id).filter { !freshIDs.contains($0) }
        } else if previous.items.contains(where: { !freshIDs.contains($0.id) }) {
            Self.logger.notice(
                "Re-read of \(itemID.rawValue, privacy: .public) was incomplete; leaving its missing items in place"
            )
        }

        let changes = MTPListingChanges(changed: changed, removed: removed)
        noteRefreshOutcome(
            of: itemID,
            foundChanges: !changes.changed.isEmpty || !changes.removed.isEmpty
        )
        return changes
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

        // Handles are only as current as the listing that produced them, and
        // this responder reuses them for unrelated objects. Wrong bytes in a
        // copied file are the worst outcome available here, so confirm the
        // handle still names this item before transferring. One extra round
        // trip is noise against a download.
        let handle = try await resolveVerifiedHandle(for: id, expecting: requestedItem)

        do {
            try await session.perform { device in
                let result = destination.path.withCString { path in
                    guard let progress else {
                        return LIBMTP_Get_File_To_File(device, handle, path, nil, nil)
                    }
                    // The callback runs on this queue inside the blocking C
                    // call, so passing the object unretained is safe: the
                    // caller holds it for the whole transfer.
                    return withExtendedLifetime(progress) {
                        LIBMTP_Get_File_To_File(
                            device,
                            handle,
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
                        MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not download \(id)."
                    )
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    func thumbnail(for id: MTPItemID) async throws -> Data? {
        guard id.kind == .object else { return nil }
        let requestedItem = try await item(for: id)
        guard thumbnailPolicy.decision(for: requestedItem) == .ask else { return nil }

        // Unlike content, a stale handle here costs at worst one wrong preview
        // that the next enumeration corrects, so this skips verification and
        // self-heals instead: a failure re-lists the parent and retries once.
        //
        // Only a listing old enough for the responder to have renumbered its
        // handles is worth that re-read, though. Retrying on every miss meant a
        // full folder listing per item without a preview — measured as eight
        // consecutive re-reads of one folder, which on a large folder is
        // seconds of the USB queue that Finder is waiting on for thumbnails.
        var read = try await readThumbnail(for: id)
        if read.isMiss,
           let parent = id.parent,
           let age = listings.age(of: parent),
           age >= MTPTuning.listingFreshnessWindow {
            listings.remove(parent)
            read = try await readThumbnail(for: id)
        }

        switch read {
        case .preview(let data):
            thumbnailPolicy.recordPreview()
            return data

        case .notAsked(let reason):
            // Nothing reached the responder, so this says nothing about whether
            // it can answer. Counting it is what let a lookup that failed
            // locally — no USB traffic at all — stand as evidence that the
            // device was broken.
            Self.logger.info(
                "No preview for \(id.rawValue, privacy: .public): \(reason, privacy: .public). Not counted against the device."
            )
            return nil

        case .deviceReturnedNothing(let code, let detail):
            // Carries the responder's own answer because a miss used to be
            // ambiguous: an object with no embedded preview and a request that
            // failed both arrived here as nil, and the error that would have
            // told them apart was cleared without ever being read.
            let reported = detail ?? "no error reported"
            Self.logger.info(
                "Device returned no preview for \(id.rawValue, privacy: .public) (LIBMTP_Get_Thumbnail = \(code, privacy: .public)): \(reported, privacy: .public)"
            )
            // Some responders do not implement GetThumb at all. Stop paying a
            // USB round trip per item once that is clear.
            if thumbnailPolicy.recordMiss(for: requestedItem) {
                // At notice level, and carrying the last answer, because this is
                // the line that survives: the per-item detail above is info and
                // ages out of the buffer long before anyone goes looking for why
                // previews stopped.
                Self.logger.notice(
                    "Device does not provide MTP thumbnails; backing off thumbnail requests. Last answer, for \(id.rawValue, privacy: .public) (LIBMTP_Get_Thumbnail = \(code, privacy: .public)): \(reported, privacy: .public)"
                )
            }
            return nil
        }
    }

    /// The outcome of one attempt to read a preview.
    ///
    /// Kept apart because only one of these is evidence about the device.
    /// Collapsing them all into `nil` is what allowed a handle that could not be
    /// resolved locally to count towards backing the device off.
    private enum ThumbnailRead: Sendable {
        case preview(Data)
        /// The device was asked and gave back no image.
        case deviceReturnedNothing(code: Int32, detail: String?)
        /// The request never reached the device.
        case notAsked(reason: String)

        var isMiss: Bool {
            if case .preview = self { return false }
            return true
        }
    }

    private func readThumbnail(for id: MTPItemID) async throws -> ThumbnailRead {
        guard let handle = try await resolveHandle(for: id) else {
            return .notAsked(reason: "no handle for it in its parent's listing")
        }
        // The one call in this file that yields. Finder asks for previews a
        // screenful at a time, so this is the only operation that ever forms a
        // backlog long enough to hold up a folder someone just opened. The
        // listing `resolveHandle` may have needed above is left interactive: it
        // happens at most once per folder per freshness window, where these
        // arrive by the dozen.
        return try await session.perform(lane: .deferrable) { device in
            var pointer: UnsafeMutablePointer<UInt8>?
            var size: UInt32 = 0
            let result = LIBMTP_Get_Thumbnail(device, handle, &pointer, &size)
            guard result == 0, let pointer, size > 0 else {
                // A device without an embedded thumbnail for this object is
                // normal, not a session failure, so this reports rather than
                // throws and the MTP session stays open. The errorstack is read
                // out before it is cleared, though: it is the only thing that
                // separates "nothing to give" from "the request failed", and
                // discarding it unread is what made this undiagnosable.
                let detail = MTPDeviceSession.errorDetail(from: device)
                if let pointer { free(pointer) }
                return ThumbnailRead.deviceReturnedNothing(code: result, detail: detail)
            }
            defer { free(pointer) }
            return ThumbnailRead.preview(Data(bytes: pointer, count: Int(size)))
        }
    }

    // MARK: - Mutation

    func createFolder(named name: String, in parent: MTPItemID) async throws -> MTPItem {
        let id = try await validatedDestination(named: name, in: parent)
        let parentHandle = try await writeParentHandle(for: parent)
        let storageID = parent.storageID

        let handle = try await session.perform { device -> UInt32 in
            guard let mutableName = strdup(name) else {
                throw MTPBackendError.operationFailed("Out of memory naming the new folder.")
            }
            defer { free(mutableName) }
            let handle = LIBMTP_Create_Folder(device, mutableName, parentHandle, storageID)
            guard handle != 0 else {
                throw MTPBackendError.operationFailed(
                    MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not create the folder."
                )
            }
            return handle
        }

        let folder = MTPItem(
            id: id,
            storageID: storageID,
            parentID: parent,
            name: name,
            kind: .folder,
            size: nil,
            modificationDate: Date()
        )
        record(folder, handle: handle, in: parent)
        Self.logger.info("Created folder \(id.rawValue, privacy: .public) as handle \(handle)")
        return folder
    }

    func createFile(
        named name: String,
        in parent: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        let id = try await validatedDestination(named: name, in: parent)
        let item = try await send(source, named: name, to: parent, progress: progress)
        Self.logger.info("Uploaded \(id.rawValue, privacy: .public)")
        return item
    }

    func deleteItem(_ id: MTPItemID, recursive: Bool) async throws {
        let item = try await self.item(for: id)
        guard item.kind != .storage else {
            throw MTPBackendError.writeUnsupported("deleting a storage")
        }
        if !recursive, item.kind.isContainer {
            // Read the folder before touching it. The answer decides whether
            // this call is allowed at all, so a listing from twenty seconds ago
            // is not good enough.
            guard try await listing(of: id, refresh: true).items.isEmpty else {
                throw MTPBackendError.containerNotEmpty(id)
            }
        }

        try await deleteSubtree(item)

        listings.removeSubtree(at: id)
        if let parent = id.parent {
            listings.remove(parent)
        }
        cache.removeSubtree(at: id)
        Self.logger.info("Deleted \(id.rawValue, privacy: .public)")
    }

    func moveItem(
        _ id: MTPItemID,
        toParent parent: MTPItemID,
        named name: String
    ) async throws -> MTPItem {
        let item = try await self.item(for: id)
        guard item.kind != .storage else {
            throw MTPBackendError.writeUnsupported("moving a storage")
        }

        let destination = parent.appending(name)
        guard destination != id else { return item }
        // A folder dropped inside itself would detach the whole subtree from
        // the tree, and MTP has no notion of the cycle that creates.
        guard !destination.isDescendant(of: id) else {
            throw MTPBackendError.operationFailed("A folder cannot be moved inside itself.")
        }
        guard parent.storageID == id.storageID else {
            // MoveObject across storages is optional in MTP and Android
            // responders reject it. Copying instead would be a different
            // operation with a different failure mode; say so rather than
            // pretending.
            throw MTPBackendError.writeUnsupported("moving between storages")
        }
        _ = try await validatedDestination(named: name, in: parent)

        let handle = try await resolveVerifiedHandle(for: id, expecting: item)
        let didMove = parent != id.parent
        let didRename = name != item.name

        // Ordered move-then-rename so that a device which refuses MoveObject
        // outright — some responders do — fails before the name has been
        // touched, leaving the item exactly as it was.
        if didMove {
            let parentHandle = try await writeParentHandle(for: parent)
            try await session.perform { device in
                guard LIBMTP_Move_Object(device, handle, parent.storageID, parentHandle) == 0 else {
                    throw MTPBackendError.operationFailed(
                        MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not move the object."
                    )
                }
            }
        }
        if didRename {
            do {
                try await setFilename(name, on: handle)
            } catch {
                // The move already landed. Put the object back where it was so
                // the failure leaves one recoverable state rather than an item
                // at a path nobody asked for.
                if didMove, let originalParent = id.parent {
                    await rollBackMove(of: handle, to: originalParent)
                }
                throw error
            }
        }

        let moved = MTPItem(
            id: destination,
            storageID: destination.storageID,
            parentID: parent,
            name: name,
            kind: item.kind,
            size: item.size,
            modificationDate: item.modificationDate
        )
        // Both listings are dropped rather than patched: the handles under a
        // moved folder are unchanged, but every identifier below it is not, and
        // a half-rewritten listing is worse than one re-read.
        listings.removeSubtree(at: id)
        if let originalParent = id.parent { listings.remove(originalParent) }
        listings.remove(parent)
        cache.moveSubtree(from: id, to: destination)
        cache.merge([moved])
        Self.logger.info(
            "Moved \(id.rawValue, privacy: .public) to \(destination.rawValue, privacy: .public)"
        )
        return moved
    }

    func replaceContents(
        of id: MTPItemID,
        from source: URL,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        let existing = try await item(for: id)
        guard existing.kind == .file else {
            throw MTPBackendError.contentsUnavailable(id)
        }
        guard let parent = id.parent else {
            throw MTPBackendError.itemNotFound(id)
        }

        // MTP cannot rewrite an object in place, so this is upload, delete,
        // rename. The new bytes are sent first and under a different name: the
        // ordering that deletes first would lose the file outright if the phone
        // filled up or was unplugged partway through the upload.
        let temporaryName = Self.temporaryUploadName(for: existing.name)
        let uploaded = try await send(source, named: temporaryName, to: parent, progress: progress)

        do {
            try await deleteSubtree(existing)
        } catch {
            // The original is still there and now has a sibling holding the new
            // bytes. Remove the sibling rather than leave one behind on every
            // failed save.
            try? await deleteSubtree(uploaded)
            listings.remove(parent)
            throw error
        }

        let handle = try await resolveVerifiedHandle(for: uploaded.id, expecting: uploaded)
        try await setFilename(existing.name, on: handle)

        let replaced = MTPItem(
            id: id,
            storageID: id.storageID,
            parentID: parent,
            name: existing.name,
            kind: .file,
            size: uploaded.size,
            modificationDate: Date()
        )
        listings.remove(parent)
        cache.merge([replaced])
        Self.logger.info("Replaced the contents of \(id.rawValue, privacy: .public)")
        return replaced
    }

    /// Sends a local file into a container and returns it as it now exists.
    private func send(
        _ source: URL,
        named name: String,
        to parent: MTPItemID,
        progress: MTPTransferProgress?
    ) async throws -> MTPItem {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let parentHandle = try await writeParentHandle(for: parent)
        let storageID = parent.storageID
        let sourcePath = source.path

        let handle = try await session.perform { device -> UInt32 in
            guard let metadata = LIBMTP_new_file_t() else {
                throw MTPBackendError.operationFailed("Out of memory describing the upload.")
            }
            // `LIBMTP_destroy_file_t` frees `filename`, so the copy handed over
            // here is owned by libmtp from this point.
            defer { LIBMTP_destroy_file_t(metadata) }
            metadata.pointee.filename = strdup(name)
            metadata.pointee.filesize = size
            metadata.pointee.parent_id = parentHandle
            metadata.pointee.storage_id = storageID
            metadata.pointee.filetype = Self.filetype(forName: name)

            let result = sourcePath.withCString { path -> Int32 in
                guard let progress else {
                    return LIBMTP_Send_File_From_File(device, path, metadata, nil, nil)
                }
                return withExtendedLifetime(progress) {
                    LIBMTP_Send_File_From_File(
                        device,
                        path,
                        metadata,
                        { sent, total, context in
                            guard let context else { return 0 }
                            let progress = Unmanaged<MTPTransferProgress>
                                .fromOpaque(context)
                                .takeUnretainedValue()
                            progress.report(sent: sent, total: total)
                            return progress.isCancelled ? 1 : 0
                        },
                        Unmanaged.passUnretained(progress).toOpaque()
                    )
                }
            }
            guard result == 0 else {
                if progress?.isCancelled == true {
                    throw CancellationError()
                }
                throw MTPBackendError.operationFailed(
                    MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not upload \(name)."
                )
            }
            return metadata.pointee.item_id
        }

        let uploaded = MTPItem(
            id: parent.appending(name),
            storageID: storageID,
            parentID: parent,
            name: name,
            kind: .file,
            size: size,
            modificationDate: Date()
        )
        record(uploaded, handle: handle, in: parent)
        return uploaded
    }

    /// Deletes an object, emptying a container first.
    ///
    /// A responder is free to refuse DeleteObject on a non-empty association,
    /// and nothing in the protocol says which will. Emptying it depth-first
    /// costs a round trip per object but behaves the same everywhere, and a
    /// folder deletion is something a person asked for and is waiting on
    /// exactly once.
    private func deleteSubtree(_ item: MTPItem) async throws {
        if item.kind.isContainer {
            for child in try await listing(of: item.id, refresh: true).items {
                try await deleteSubtree(child)
            }
        }

        let handle = try await resolveVerifiedHandle(for: item.id, expecting: item)
        try await session.perform { device in
            guard LIBMTP_Delete_Object(device, handle) == 0 else {
                throw MTPBackendError.operationFailed(
                    MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not delete \(item.name)."
                )
            }
        }
        listings.remove(item.id)
    }

    private func setFilename(_ name: String, on handle: UInt32) async throws {
        try await session.perform { device in
            guard let mutableName = strdup(name) else {
                throw MTPBackendError.operationFailed("Out of memory naming the object.")
            }
            defer { free(mutableName) }
            guard LIBMTP_Set_Object_Filename(device, handle, mutableName) == 0 else {
                throw MTPBackendError.operationFailed(
                    MTPDeviceSession.errorDetail(from: device) ?? "libmtp could not rename the object."
                )
            }
        }
    }

    private func rollBackMove(of handle: UInt32, to parent: MTPItemID) async {
        do {
            let parentHandle = try await writeParentHandle(for: parent)
            try await session.perform { device in
                if LIBMTP_Move_Object(device, handle, parent.storageID, parentHandle) != 0 {
                    LIBMTP_Clear_Errorstack(device)
                }
            }
        } catch {
            Self.logger.error(
                "Could not put handle \(handle) back in \(parent.rawValue, privacy: .public) after a failed rename"
            )
        }
        listings.remove(parent)
    }

    /// The parent handle a write operation should name for a container.
    ///
    /// A storage root is `LIBMTP_FILES_AND_FOLDERS_ROOT`, the same sentinel
    /// listing uses — not zero. The device is asymmetric here and it is worth
    /// being explicit about why, because zero looks correct: the bulk property
    /// query reports objects sitting in a storage root with `ParentObject` 0,
    /// so zero is what the device *says* a root child's parent is. It is not
    /// what the device *accepts* when creating one. Android's responder maps
    /// the sentinel to the storage root in `SendObjectInfo` and treats any
    /// other value as a real object handle, so zero comes back as
    /// "PTP Invalid Object Handle" — measured on a Pixel 6a, where creating a
    /// folder at the storage root failed on 0 and succeeded on the sentinel.
    private func writeParentHandle(for parent: MTPItemID) async throws -> UInt32 {
        guard parent.kind == .object else { return Self.rootParentHandle }
        let container = try await item(for: parent)
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(parent)
        }
        return try await resolveVerifiedHandle(for: parent, expecting: container)
    }

    /// Confirms a container will accept a new name, and returns the identifier
    /// that name will have.
    ///
    /// MTP itself permits two objects with the same name in one folder. This
    /// provider cannot represent that — the path is the identity — so the check
    /// is not politeness, it is what keeps two objects from claiming one
    /// identifier.
    private func validatedDestination(
        named name: String,
        in parent: MTPItemID
    ) async throws -> MTPItemID {
        guard !name.isEmpty, !name.contains("/") else {
            throw MTPBackendError.operationFailed("“\(name)” is not a usable name on this device.")
        }
        let container = try await item(for: parent)
        guard container.kind.isContainer else {
            throw MTPBackendError.notAContainer(parent)
        }
        let id = parent.appending(name)
        // Read fresh: the folder may have been listed minutes ago, and a
        // collision missed here is a duplicate identifier rather than a
        // recoverable error.
        if try await listing(of: parent, refresh: true).items.contains(where: { $0.name == name }) {
            throw MTPBackendError.nameInUse(id)
        }
        return id
    }

    /// Adds a just-created object to the caches, so the folder it landed in can
    /// be answered without re-reading the device first.
    private func record(_ item: MTPItem, handle: UInt32, in parent: MTPItemID) {
        listings.insert(item, handle: handle, into: parent)
        cache.merge([item])
    }

    private static func temporaryUploadName(for name: String) -> String {
        // Dot-prefixed so that if a failure strands one, Finder does not show
        // it; suffixed so it cannot collide with the file being replaced.
        ".macmtp-\(UUID().uuidString.prefix(8))-\(name)"
    }

    /// Android maps an object's format from its own name in most cases, but
    /// sending a plausible format up front keeps media out of the "unknown"
    /// bucket that some responders decline to index.
    private static func filetype(forName name: String) -> LIBMTP_filetype_t {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": LIBMTP_FILETYPE_JPEG
        case "png": LIBMTP_FILETYPE_PNG
        case "gif": LIBMTP_FILETYPE_GIF
        case "bmp": LIBMTP_FILETYPE_BMP
        case "tif", "tiff": LIBMTP_FILETYPE_TIFF
        case "heic", "heif": LIBMTP_FILETYPE_UNKNOWN
        case "mp3": LIBMTP_FILETYPE_MP3
        case "m4a": LIBMTP_FILETYPE_M4A
        case "wav": LIBMTP_FILETYPE_WAV
        case "flac": LIBMTP_FILETYPE_FLAC
        case "ogg": LIBMTP_FILETYPE_OGG
        case "mp4", "m4v": LIBMTP_FILETYPE_MP4
        case "mov": LIBMTP_FILETYPE_QT
        case "avi": LIBMTP_FILETYPE_AVI
        case "wmv": LIBMTP_FILETYPE_WMV
        case "mpg", "mpeg": LIBMTP_FILETYPE_MPEG
        case "3gp": LIBMTP_FILETYPE_MP4
        case "txt", "log", "md": LIBMTP_FILETYPE_TEXT
        case "html", "htm": LIBMTP_FILETYPE_HTML
        case "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx":
            LIBMTP_FILETYPE_DOC
        case "zip": LIBMTP_FILETYPE_UNKNOWN
        default: LIBMTP_FILETYPE_UNKNOWN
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
            folderHandle = Self.rootParentHandle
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
            "Listed \(handles.count) child handles in \(Self.milliseconds(since: listingStart)) ms"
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
                "Read \(read.items.count) items with per-object metadata in \(Self.milliseconds(since: perItemStart)) ms"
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

    private func bulkListing(
        folderID: MTPItemID,
        folderHandle: UInt32,
        handles: [UInt32],
        lane: MTPUSBScheduler.Lane
    ) async throws -> (items: [MTPItem], handlesByName: [String: UInt32], isComplete: Bool)? {
        guard bulkMetadata.isEnabled, handles.count >= MTPTuning.bulkFolderThreshold else {
            return nil
        }

        let bulkStart = DispatchTime.now()
        // MTP reports objects directly inside a storage with parent object 0,
        // so a storage root is queryable the same way.
        let queryHandle = folderID.kind == .storage ? 0 : folderHandle
        guard let bulk = try await session.perform(lane: lane, { device in
            Self.bulkChildren(
                from: device,
                folderID: folderID,
                parentHandle: queryHandle,
                handles: handles
            )
        }) else {
            // A rejection costs the shim's own two attempts before it reports
            // one, and every folder above the threshold now asks. On a
            // responder that simply cannot answer this query that is pure
            // waste repeated per folder, so stop asking once it is clear —
            // while leaving room for a phone that failed one folder because it
            // was busy.
            if bulkMetadata.recordRejection() {
                Self.logger.notice(
                    "Device does not answer bulk folder metadata; using per-item metadata for this session"
                )
            } else {
                Self.logger.notice("Device rejected bulk folder metadata; using per-item fallback")
            }
            return nil
        }
        bulkMetadata.recordAnswer()

        let liveHandles = Set(handles)
        let live = bulk.entries.filter { liveHandles.contains($0.handle) }
        // Objects the phone removed between the two reads are normal, and on a
        // large folder tolerating a few of them is much cheaper than re-reading
        // thousands of objects one at a time. On a small folder it is not: three
        // missing out of eight is most of the folder silently gone, and the
        // fallback it would avoid costs eight round trips. So the slack only
        // applies where falling back is what actually hurts.
        let maximumMissing = handles.count >= MTPTuning.bulkMissingToleranceFloor
            ? max(3, handles.count / 100)
            : 0
        guard handles.count - live.count <= maximumMissing else {
            Self.logger.notice(
                "Rejected incomplete bulk folder metadata: \(live.count) of \(handles.count) handles"
            )
            return nil
        }

        // What verification tests is whether this build reads this libmtp's
        // structure layout correctly, which is a fact about the process and not
        // about the folder. Once a real comparison has agreed, no later folder
        // can fail for the reason this check exists, so it stops costing three
        // metadata round trips on every folder read.
        if bulkMetadata.needsVerification {
            switch try await session.perform(lane: lane, { device in
                Self.bulkResultsMatchPerObjectMetadata(live, device: device)
            }) {
            case .matched:
                bulkMetadata.recordVerified()
            case .inconclusive:
                // Every sampled object had vanished by the time it was read
                // back. That is normal on a live phone and proves nothing, so
                // the next folder is sampled too.
                break
            case .mismatched:
                // Wrong-but-plausible values mean this build is misreading
                // libmtp's layout. Per-object metadata is the only trustworthy
                // source for the rest of the session.
                bulkMetadata.disable()
                Self.logger.error(
                    "Bulk folder metadata disagreed with per-object metadata; disabling it for this session"
                )
                return nil
            }
        }

        // The transaction count is the measurement this path is tuned on: one
        // means the responder described the whole folder at once, and five means
        // it refused and the older property-at-a-time shape carried it.
        Self.logger.info(
            """
            Loaded \(live.count) items with bulk folder metadata in \
            \(Self.milliseconds(since: bulkStart)) ms \
            over \(bulk.transactions) USB transaction(s)
            """
        )
        var items: [MTPItem] = []
        var handlesByName: [String: UInt32] = [:]
        for entry in live {
            items.append(entry.item)
            handlesByName[entry.item.name] = entry.handle
        }
        // Accepting a result a few objects short is a separate judgement from
        // calling it a complete account of the folder: the tolerance above says
        // this listing is good enough to show, not that everything absent from
        // it is gone from the phone.
        return (items, handlesByName, live.count == handles.count)
    }

    private struct BulkEntry {
        let item: MTPItem
        let handle: UInt32
    }

    enum BulkVerification {
        /// At least one entry was read back and agreed.
        case matched
        /// An entry was read back and disagreed.
        case mismatched
        /// Nothing could be compared, because every sampled object had gone.
        case inconclusive
    }

    /// Reads a few entries back through the per-object path this shim replaces.
    /// A libmtp whose structure layout differs from the one the shim mirrors
    /// returns plausible-looking values rather than an error, so the only real
    /// defense is comparing against metadata read the slow, supported way.
    ///
    /// The inconclusive case is what keeps this honest as a once-per-device
    /// check: a run where every sample had vanished compared nothing, and
    /// treating that as agreement would retire the check without it ever having
    /// looked at anything.
    private static func bulkResultsMatchPerObjectMetadata(
        _ entries: [BulkEntry],
        device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>
    ) -> BulkVerification {
        let sampleIndices = Set([0, entries.count / 2, entries.count - 1])
        var compared = 0
        for index in sampleIndices.sorted() {
            guard entries.indices.contains(index) else { continue }
            let entry = entries[index]
            guard let file = LIBMTP_Get_Filemetadata(device, entry.handle) else {
                // The object disappeared between the two reads. That is normal
                // on a live phone and says nothing about the layout.
                LIBMTP_Clear_Errorstack(device)
                continue
            }
            defer { LIBMTP_destroy_file_t(file) }

            let name = file.pointee.filename.map { String(cString: $0) }
            let isFolder = file.pointee.filetype == LIBMTP_FILETYPE_FOLDER
            guard name == entry.item.name,
                  isFolder == (entry.item.kind == .folder),
                  isFolder || file.pointee.filesize == entry.item.size
            else {
                return .mismatched
            }
            compared += 1
        }
        return compared > 0 ? .matched : .inconclusive
    }

    private static func bulkChildren(
        from device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>,
        folderID: MTPItemID,
        parentHandle: UInt32,
        handles: [UInt32]
    ) -> (entries: [BulkEntry], transactions: Int)? {
        var metadata: UnsafeMutablePointer<macmtp_child_metadata_t>?
        var count = 0
        var transactions: Int32 = 0
        // The child list is handed over rather than asked for. A depth-one
        // property list describes the folder itself and, on some responders,
        // objects belonging to other parents; the shim used to spend a whole
        // ParentObject transaction sorting that out when this list already
        // says it. Measured on a Pixel 6a's 1924-item camera folder, that one
        // query was 63 to 108 ms.
        guard handles.withUnsafeBufferPointer({ buffer in
            macmtp_get_folder_children_metadata(
                device,
                parentHandle,
                buffer.baseAddress,
                buffer.count,
                &metadata,
                &count,
                &transactions
            )
        }) == 0 else {
            return nil
        }
        defer { macmtp_free_folder_children_metadata(metadata, count) }
        guard let metadata, count > 0 else { return ([], Int(transactions)) }

        let entries: [BulkEntry] = (0..<count).compactMap { index in
            let value = metadata[index]
            guard let filename = value.filename else { return nil }
            let name = String(cString: filename)
            guard !name.isEmpty else { return nil }
            let isFolder = value.object_format == MACMTP_FORMAT_ASSOCIATION
            return BulkEntry(
                item: MTPItem(
                    id: folderID.appending(name),
                    storageID: folderID.storageID,
                    parentID: folderID,
                    name: name,
                    kind: isFolder ? .folder : .file,
                    size: isFolder ? nil : value.object_size
                    // No modification date. Asking for one is a fourth
                    // folder-scoped transaction, and DateModified measured 525
                    // to 581 ms against the whole read's 1229 ms on a Pixel
                    // 6a's camera folder — a 43% slower folder for a column.
                    // Finder shows FileProviderItem's placeholder instead.
                ),
                handle: value.object_id
            )
        }
        return (entries, Int(transactions))
    }

    private static func makeItem(from file: LIBMTP_file_t, in folderID: MTPItemID) -> MTPItem? {
        guard let name = file.filename.map({ String(cString: $0) }), !name.isEmpty else {
            return nil
        }
        let isFolder = file.filetype == LIBMTP_FILETYPE_FOLDER

        return MTPItem(
            id: folderID.appending(name),
            storageID: folderID.storageID,
            parentID: folderID,
            name: name,
            kind: isFolder ? .folder : .file,
            size: isFolder ? nil : file.filesize,
            modificationDate: file.modificationdate > 0
                ? Date(timeIntervalSince1970: TimeInterval(file.modificationdate))
                : nil
        )
    }

    private static func milliseconds(since start: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000)
    }

}

/// One folder's contents as read in the current session, with the handles that
/// backed them at the time.
private struct MTPDirectoryListing: Sendable {
    let items: [MTPItem]
    let handlesByName: [String: UInt32]
    let readAt: Date
    /// Whether every handle the folder reported was described. A listing that
    /// is merely good enough to show is not evidence that anything missing from
    /// it has been deleted.
    let isComplete: Bool

    init(
        items: [MTPItem],
        handlesByName: [String: UInt32],
        readAt: Date = Date(),
        isComplete: Bool = true
    ) {
        self.items = items
        self.handlesByName = handlesByName
        self.readAt = readAt
        self.isComplete = isComplete
    }

    var age: TimeInterval {
        Date().timeIntervalSince(readAt)
    }

    /// This listing with its read time pushed out of every freshness window.
    ///
    /// Used when the device says the folder changed. The items stay, so a
    /// window Finder is already showing keeps its contents and nothing blanks,
    /// but the listing now reads as old — which is what makes the next
    /// enumeration owe a re-read and makes that re-read actually touch USB
    /// instead of being answered from inside the freshness window.
    func backdated() -> MTPDirectoryListing {
        MTPDirectoryListing(
            items: items,
            handlesByName: handlesByName,
            readAt: .distantPast,
            isComplete: isComplete
        )
    }

    /// This listing with one more item in it, keeping the read time so a
    /// created object does not make a stale listing look fresh.
    func inserting(_ item: MTPItem, handle: UInt32) -> MTPDirectoryListing {
        var updated = items.filter { $0.name != item.name }
        updated.append(item)
        updated.sort(by: MTPItem.precedesInFolderListing)
        var handles = handlesByName
        handles[item.name] = handle
        return MTPDirectoryListing(
            items: updated,
            handlesByName: handles,
            readAt: readAt,
            isComplete: isComplete
        )
    }
}

/// Everything this session knows about the folders it has read: their contents,
/// the handles that backed those contents, and the read that is in flight for a
/// folder nobody has an answer for yet.
///
/// One type and one lock, because the two are the same question. A caller that
/// finds no listing has to start a read; a caller that arrives while that read
/// is running has to join it rather than start a second one — Finder issues
/// overlapping enumerations of the same folder, and each used to run its own
/// listing and bulk query. Measured on a 1916-item folder: three concurrent
/// reads of the same contents.
private final class MTPFolderCache: @unchecked Sendable {
    private let lock = NSLock()
    private var listingsByFolder: [MTPItemID: MTPDirectoryListing] = [:]
    private var readsInFlight: [MTPItemID: Task<MTPDirectoryListing, Error>] = [:]

    func listing(for folder: MTPItemID) -> MTPDirectoryListing? {
        lock.withLock { listingsByFolder[folder] }
    }

    /// How long ago this folder was read, or `nil` if it is not cached.
    func age(of folder: MTPItemID) -> TimeInterval? {
        lock.withLock { listingsByFolder[folder]?.age }
    }

    func store(_ listing: MTPDirectoryListing, for folder: MTPItemID) {
        lock.withLock { listingsByFolder[folder] = listing }
    }

    /// Returns the read already running for this folder, or starts one. The
    /// second element is `true` only for the caller that started it, which is
    /// the caller responsible for clearing it.
    func read(
        of folder: MTPItemID,
        start: () -> Task<MTPDirectoryListing, Error>
    ) -> (Task<MTPDirectoryListing, Error>, Bool) {
        lock.withLock {
            if let existing = readsInFlight[folder] {
                return (existing, false)
            }
            let task = start()
            readsInFlight[folder] = task
            return (task, true)
        }
    }

    func finishRead(of folder: MTPItemID) {
        _ = lock.withLock { readsInFlight.removeValue(forKey: folder) }
    }

    /// Adds a newly created object to its folder's listing, if that folder has
    /// one. A folder nobody has listed needs nothing: the next read finds it.
    func insert(_ item: MTPItem, handle: UInt32, into folder: MTPItemID) {
        lock.withLock {
            guard let existing = listingsByFolder[folder] else { return }
            listingsByFolder[folder] = existing.inserting(item, handle: handle)
        }
    }

    /// Backdates a folder's listing so it is served but owes a re-read.
    ///
    /// Deliberately not `remove`. Dropping the listing would also drop the
    /// handles it discovered, and a fill part-way through that folder reads its
    /// batches out of exactly this snapshot — so removing it mid-fill would
    /// re-read the device underneath a fill and renumber the offsets it is
    /// working through.
    func markStale(_ folder: MTPItemID) {
        lock.withLock {
            guard let existing = listingsByFolder[folder] else { return }
            listingsByFolder[folder] = existing.backdated()
        }
    }

    /// What every cached listing knows about handles, for resolving an event.
    func handleSnapshots() -> [MTPFolderHandleSnapshot] {
        lock.withLock {
            listingsByFolder.map { folder, listing in
                MTPFolderHandleSnapshot(
                    folder: folder,
                    handlesByName: listing.handlesByName,
                    containerNames: Set(
                        listing.items.filter(\.kind.isContainer).map(\.name)
                    )
                )
            }
        }
    }

    func remove(_ folder: MTPItemID) {
        _ = lock.withLock { listingsByFolder.removeValue(forKey: folder) }
    }

    /// Drops the listings of every folder below `folder`, and of `folder`
    /// itself. Used after a delete or a move, where the identifiers those
    /// listings are filed under no longer name anything.
    func removeSubtree(at folder: MTPItemID) {
        lock.withLock {
            let affected = listingsByFolder.keys.filter {
                $0 == folder || $0.isDescendant(of: folder)
            }
            for key in affected {
                listingsByFolder.removeValue(forKey: key)
            }
        }
    }

    func removeAll() {
        lock.withLock { listingsByFolder.removeAll() }
    }
}

/// Whether the version-pinned bulk-property shim may still be used for this
/// device, and whether it has yet been checked against per-object metadata. It
/// is switched off for the rest of the session as soon as its results fail
/// verification.
private final class MTPBulkMetadataSupport: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = true
    private var verified = false
    private var consecutiveRejections = 0

    var isEnabled: Bool { lock.withLock { enabled } }

    /// Whether the next bulk result should be sampled back through the
    /// per-object path. True until one comparison has actually agreed.
    var needsVerification: Bool { lock.withLock { !verified } }

    func recordVerified() { lock.withLock { verified = true } }

    /// Records a folder the shim could not answer for. Returns `true` the one
    /// time that retires the bulk path.
    func recordRejection() -> Bool {
        lock.withLock {
            consecutiveRejections += 1
            guard enabled, consecutiveRejections >= MTPTuning.bulkRejectionsBeforeDisabling else {
                return false
            }
            enabled = false
            return true
        }
    }

    /// Records a folder the shim did answer for, whatever the result turns out
    /// to say. One answer proves the query shape works, so a later isolated
    /// failure starts counting again from zero.
    func recordAnswer() { lock.withLock { consecutiveRejections = 0 } }

    func disable() { lock.withLock { enabled = false } }
}

/// The C callback libmtp runs when an event transfer completes.
///
/// It runs on whichever thread is inside libusb's event loop at the time. That
/// is usually this backend's pump, but a blocking bulk transfer pumps libusb
/// too, so during a download it is the scheduler thread part-way through
/// moving a file. It therefore records what arrived and returns, touching
/// neither the device nor anything that could wait on the queue it is standing
/// in.
private func libMTPEventArrived(
    _ result: Int32,
    _ event: LIBMTP_event_t,
    _ parameter: UInt32,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    Unmanaged<LibMTPEventReader>.fromOpaque(context)
        .takeUnretainedValue()
        .record(result: result, event: event, parameter: parameter)
}

/// Keeps one event reader per device for the lifetime of the process.
///
/// This exists for the same reason `MTPDeviceHandleRegistry` does, and it is
/// not optional. `LIBMTP_Read_Event_Async` takes a bare pointer and holds it
/// until the transfer completes, and libmtp offers no way to cancel one that is
/// outstanding. macOS builds more than one extension instance per process —
/// observed here, two backends for the same device inside one PID — so a reader
/// owned by a backend is a reader that can be deallocated while its transfer is
/// still armed. The next instance's pump then completes that transfer into
/// freed memory, which is a `SIGSEGV` in `objc_retain` inside the callback.
///
/// Readers are never removed. One per device for the life of the process is a
/// few bytes, and it is what makes the pointer handed to libmtp permanently
/// valid.
private final class LibMTPEventReaderRegistry: @unchecked Sendable {
    static let shared = LibMTPEventReaderRegistry()

    private let lock = NSLock()
    private var readersByDeviceID: [String: LibMTPEventReader] = [:]

    private init() {}

    func reader(for deviceID: String) -> LibMTPEventReader {
        lock.withLock {
            if let existing = readersByDeviceID[deviceID] {
                return existing
            }
            let reader = LibMTPEventReader()
            readersByDeviceID[deviceID] = reader
            return reader
        }
    }
}

/// Reads the phone's own change notifications off the interrupt endpoint.
///
/// Measured on a Pixel 6a: a camera capture sends `ObjectAdded`, then
/// `ObjectInfoChanged`, then `ObjectRemoved` and `ObjectAdded` again as the
/// pending file is republished under a new handle. A phone charging over USB
/// also sends a battery-level `DevicePropChanged` every half minute or so,
/// which is dropped here rather than waking anything.
///
/// The async API is used rather than `LIBMTP_Read_Event`, which blocks until an
/// event arrives and would hold the one serialized queue open indefinitely.
/// `LIBMTP_Read_Event_Async` submits an interrupt transfer and returns, and the
/// pump below collects it. Measured with a standalone harness against the same
/// phone: `LIBMTP_Get_Children` returned in 2–4 ms with an event read in
/// flight, against 4–19 ms warm without one, so an armed read costs the queue
/// nothing.
private final class LibMTPEventReader: @unchecked Sendable {
    private let events = MTPDeviceEventQueue()
    private let lock = NSLock()
    private var isArmed = false
    private var armFailures = 0
    private var lastArmResult: Int32 = 0
    private var eventsSeen = 0

    /// Enough to tell an idle phone apart from a channel that never opened.
    /// This feature fails silently by nature — no events looks exactly like no
    /// changes — so the state behind the silence has to be reportable.
    struct Health: Sendable {
        let isArmed: Bool
        let armFailures: Int
        let lastArmResult: Int32
        let eventsSeen: Int
    }

    var health: Health {
        lock.withLock {
            Health(
                isArmed: isArmed,
                armFailures: armFailures,
                lastArmResult: lastArmResult,
                eventsSeen: eventsSeen
            )
        }
    }

    /// Arms a read if none is outstanding. Must run on the USB queue.
    func arm(_ device: UnsafeMutablePointer<LIBMTP_mtpdevice_t>) {
        guard !lock.withLock({ isArmed }) else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = LIBMTP_Read_Event_Async(device, libMTPEventArrived, context)
        guard result == 0 else {
            LIBMTP_Clear_Errorstack(device)
            lock.withLock {
                armFailures += 1
                lastArmResult = result
            }
            return
        }
        lock.withLock {
            isArmed = true
            lastArmResult = 0
        }
    }

    /// Lets libusb deliver anything that has completed.
    ///
    /// One millisecond rather than zero: a non-blocking poll depends on libusb
    /// having already processed the transfer, and the cost of being wrong about
    /// that is an event that waits for the next tick. One millisecond of a
    /// second-long cycle is not worth reasoning about.
    func pump() {
        var timeout = timeval(tv_sec: 0, tv_usec: 1000)
        var completed: Int32 = 0
        _ = LIBMTP_Handle_Events_Timeout_Completed(&timeout, &completed)
    }

    func record(result: Int32, event: LIBMTP_event_t, parameter: UInt32) {
        lock.withLock {
            isArmed = false
            eventsSeen += 1
        }
        guard result == 0, let translated = Self.translate(event, parameter: parameter) else {
            return
        }
        events.append(translated)
    }

    func drain() -> MTPDeviceEventQueue.Batch {
        events.drain()
    }

    func removeAll() {
        events.removeAll()
    }

    private static func translate(
        _ event: LIBMTP_event_t,
        parameter: UInt32
    ) -> MTPDeviceEvent? {
        switch event {
        case LIBMTP_EVENT_OBJECT_ADDED:
            return .objectAdded(handle: parameter)
        case LIBMTP_EVENT_OBJECT_REMOVED:
            return .objectRemoved(handle: parameter)
        case LIBMTP_EVENT_STORE_ADDED, LIBMTP_EVENT_STORE_REMOVED:
            return .storageChanged
        default:
            // Includes LIBMTP_EVENT_NONE, which is what `ObjectInfoChanged`
            // becomes: libmtp does not translate it and drops its parameter, so
            // there is no subject to act on.
            return nil
        }
    }
}
