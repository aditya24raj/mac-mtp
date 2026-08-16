@preconcurrency import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    /// Bumped whenever the anchor payload changes shape, so anchors handed out
    /// by an older build expire instead of being misread.
    private static let anchorVersion = 6
    /// How many items a folder's first enumeration reports before it claims to
    /// have finished, for a folder too large to report whole. See
    /// `completeFolderLimit` for the smaller ones, which never reach this.
    ///
    /// fileproviderd commits the pass as a unit and Finder draws nothing until
    /// it has, so this number, not the folder's size, is what the window waits
    /// on. It is charged at the expensive rate: an item recorded by an
    /// enumeration goes through materialization at user-initiated priority,
    /// timed at 9 to 15 ms each on a storage root and at roughly 50 ms each on
    /// a camera folder that was filling while it was measured, against roughly
    /// 3 ms for the same item arriving later as a change. A hundred of them
    /// kept that camera folder blank for five seconds after its contents had
    /// already been read.
    ///
    /// Deliberately equal to `completeFolderLimit`, which makes this a decision
    /// about the wait rather than about the cost. Every folder that fits arrives
    /// whole at thirty, so thirty items is the wait a person learns from using
    /// this; opening a large folder on five would beat that and then charge them
    /// a second wait they did not expect. One length of wait everywhere, and a
    /// large folder's first step holds about what a whole small folder does.
    ///
    /// What that buys is paid for in blank window, between a third of a second
    /// and a second and a half depending on which of those two rates applies to
    /// a folder about to start filling. Five was nearly free by comparison, and
    /// is what to return to if a large folder now reads as slow to open.
    private static let firstChunkSize = 30
    /// The largest folder still reported complete by its first enumeration.
    ///
    /// Withholding items is only worth what it saves, and below this size it
    /// saves nothing. MTP takes no offset or limit, so the whole folder has
    /// already been read off the device by the time the first chunk is sliced
    /// out of it. What withholding costs is that the folder then arrives as two
    /// commits instead of one, and Finder paints those on its own schedule: a
    /// 26-entry storage root opened cold showed one folder and then sat for two
    /// to three seconds before the rest appeared.
    ///
    /// The delay is not the change feed's round trip, which was measured on
    /// that same open at 55 ms — five items handed over 94 ms into the
    /// enumeration, the other twenty-one at 150 ms, every one of them persisted
    /// by fileproviderd within 400 ms. Nothing after that is the provider's.
    /// Only the number of commits is, and a folder this size needs one.
    ///
    /// What the first pass costs is a per-item persist job at userInitiated
    /// priority, timed on that open at 9 to 15 ms each, which matches the
    /// fixture rig's 8.8 ms and not the roughly 50 ms read off a camera folder
    /// mid-fill — a folder small enough to qualify starts no fill, so nothing
    /// competes with its pass. Thirty items is therefore a third of a second of
    /// blank window at worst, and it covers the storage roots this is for,
    /// measured at 22 and 26 entries.
    private static let completeFolderLimit = 30
    /// How many items each working-set change batch carries.
    ///
    /// Finder coalesces its redraws, so this is not the granularity anyone
    /// sees. Batches of 1, 2, 3, 4, 5, 5 delivered inside about 300 ms arrived
    /// on screen as a single jump of twenty, six round trips for one repaint,
    /// while batches a second apart each drew separately. The window sits
    /// somewhere between, and a batch smaller than it buys nothing at all.
    ///
    /// Efficiency alone would therefore make this as large as it can be while
    /// still landing above that window, which measured at a hundred: against a
    /// Pixel 6a's camera folder a batch comes back in about 50 ms plus 4 ms an
    /// item, putting a hundred at roughly 450 ms and thirty at about 170 ms.
    ///
    /// Thirty is below the window on purpose, and it is the same thirty as the
    /// two constants above. A fill that steps by the amount the first pass
    /// already delivered asks a person to wait the length they have learned,
    /// once, however large the folder is; stepping to a hundred afterwards is a
    /// longer wait arriving exactly when they expect the shorter one. The cost
    /// is round trips that buy no extra repaint — a 1918-item folder becomes
    /// about 64 batches where 19 carried it before — for a fill whose total
    /// work is a few milliseconds a batch.
    ///
    /// Raise it back toward a hundred if a fill now takes visibly longer to
    /// finish, since the repaints were already being coalesced and the extra
    /// round trips are the only thing that changed.
    private static let changeBatchSize = 30

    private let containerIdentifier: NSFileProviderItemIdentifier
    private let backend: any MTPBackend
    private let manager: NSFileProviderManager?
    private let remainders: FolderRemainderQueue
    private let enumeratesDocument: Bool
    private let taskRegistry = ProviderTaskRegistry()
    private let sequenceLock = NSLock()
    private var sequence = 0

    init(
        containerIdentifier: NSFileProviderItemIdentifier,
        backend: any MTPBackend,
        manager: NSFileProviderManager? = nil,
        remainders: FolderRemainderQueue = FolderRemainderQueue(),
        enumeratesDocument: Bool = false
    ) {
        self.containerIdentifier = containerIdentifier
        self.backend = backend
        self.manager = manager
        self.remainders = remainders
        self.enumeratesDocument = enumeratesDocument
        super.init()
    }

    func invalidate() {
        taskRegistry.invalidate()
        ProviderLog.enumeration.debug(
            "Invalidated enumerator for \(self.containerIdentifier.rawValue, privacy: .public)"
        )
    }

    func enumerateItems(
        for observer: NSFileProviderEnumerationObserver,
        startingAt page: NSFileProviderPage
    ) {
        let containerIdentifier = self.containerIdentifier
        let backend = self.backend
        let enumeratesDocument = self.enumeratesDocument
        let observer = UncheckedSendable(value: observer)

        guard let token = taskRegistry.begin() else { return }

        ProviderLog.enumeration.info(
            "Enumerating \(containerIdentifier.rawValue, privacy: .public)"
        )

        let taskRegistry = self.taskRegistry
        let task = Task { [weak self] in
            defer { taskRegistry.finish(token) }
            let start = DispatchTime.now()
            do {
                try Task.checkCancellation()
                let result = try await Self.firstChunk(
                    of: containerIdentifier,
                    backend: backend,
                    enumeratesDocument: enumeratesDocument
                )
                try Task.checkCancellation()
                let items: [any NSFileProviderItem] = result.items.map(FileProviderItem.init(model:))
                observer.value.didEnumerate(items)
                // Reported as the end of the enumeration even when the folder
                // holds more. Finder cannot show a partial pass, so the pass has
                // to end for anything to appear; the withheld items are owed
                // through the working set instead.
                observer.value.finishEnumerating(upTo: nil)
                ProviderLog.enumeration.info(
                    "Enumerated \(items.count) stable items for \(containerIdentifier.rawValue, privacy: .public) in \(Self.milliseconds(since: start)) ms"
                )
                if let remainder = result.remainder {
                    self?.armRemainder(remainder)
                }
            } catch is CancellationError {
                ProviderLog.enumeration.debug(
                    "Cancelled enumeration for \(containerIdentifier.rawValue, privacy: .public)"
                )
            } catch {
                ProviderLog.enumeration.error(
                    "Enumeration failed for \(containerIdentifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                observer.value.finishEnumeratingWithError(
                    FileProviderSupport.bridge(error, itemIdentifier: containerIdentifier)
                )
            }
        }
        token.install(task)
    }

    func enumerateChanges(
        for observer: NSFileProviderChangeObserver,
        from anchor: NSFileProviderSyncAnchor
    ) {
        // A filling folder repaints roughly every 700 ms, and this call is the
        // boundary that says whose 700 ms it is: the work below is an in-memory
        // slice of a folder already read, so anything else is the system taking
        // its time to come back. Splitting the two is what keeps tuning honest.
        let entry = DispatchTime.now()
        let idle = remainders.idleMilliseconds(before: entry)

        // An anchor from an older build describes a snapshot this provider can
        // no longer reason about; reporting "no changes" would strand Finder on
        // that stale listing forever. Expiring it asks for a full re-read.
        guard let sequence = Self.decode(anchor) else {
            ProviderLog.enumeration.info(
                "Expiring stale sync anchor for \(self.containerIdentifier.rawValue, privacy: .public)"
            )
            observer.finishEnumeratingWithError(
                NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.syncAnchorExpired.rawValue
                )
            )
            return
        }

        // Only the working set is pulled for changes on a replicated provider,
        // so it is the one channel a folder's withheld items can arrive on. A
        // container enumerator has nothing to report.
        guard containerIdentifier == .workingSet, let pending = remainders.next() else {
            observer.finishEnumeratingChanges(upTo: anchor, moreComing: false)
            return
        }

        let backend = self.backend
        let remainders = self.remainders
        let containerIdentifier = self.containerIdentifier
        let observer = UncheckedSendable(value: observer)

        guard let token = taskRegistry.begin() else { return }

        let taskRegistry = self.taskRegistry
        let task = Task { [weak self] in
            defer { taskRegistry.finish(token) }
            do {
                try Task.checkCancellation()
                // Never offset zero, so this reads the same folder snapshot the
                // first chunk came from rather than starting a fresh device read
                // partway through filling the window.
                let batch = try await backend.childrenPage(
                    of: pending.folder,
                    offset: pending.resumeAt,
                    limit: Self.changeBatchSize
                )
                try Task.checkCancellation()
                remainders.advance(pending.folder, resumeAt: batch.nextOffset)
                if !batch.items.isEmpty {
                    observer.value.didUpdate(batch.items.map(FileProviderItem.init(model:)))
                }
                // `moreComing` makes the system come straight back for the next
                // batch, so folders keep filling without another signal.
                observer.value.finishEnumeratingChanges(
                    upTo: self?.nextAnchor(after: sequence) ?? Self.encode(sequence + 1),
                    moreComing: !remainders.isEmpty
                )
                remainders.recordBatchCompletion()
                ProviderLog.enumeration.info(
                    "Streamed \(batch.items.count) more items of \(pending.folder.rawValue, privacy: .public), resuming at \(batch.nextOffset ?? -1, privacy: .public): \(Self.milliseconds(since: entry), privacy: .public) ms of work, \(idle ?? -1, privacy: .public) ms waiting for the system"
                )
            } catch is CancellationError {
                ProviderLog.enumeration.debug(
                    "Cancelled change enumeration for \(containerIdentifier.rawValue, privacy: .public)"
                )
            } catch {
                // The folder keeps whatever it already shows. Retiring it stops
                // a folder that cannot be read from blocking every other one
                // behind it in the queue.
                remainders.advance(pending.folder, resumeAt: nil)
                ProviderLog.enumeration.error(
                    "Could not stream the rest of \(pending.folder.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                observer.value.finishEnumeratingChanges(
                    upTo: self?.nextAnchor(after: sequence) ?? Self.encode(sequence + 1),
                    moreComing: !remainders.isEmpty
                )
                remainders.recordBatchCompletion()
            }
        }
        token.install(task)
    }

    private static func milliseconds(
        from start: DispatchTime,
        to end: DispatchTime = .now()
    ) -> UInt64 {
        (end.uptimeNanoseconds &- start.uptimeNanoseconds) / 1_000_000
    }

    private static func milliseconds(since start: DispatchTime) -> UInt64 {
        milliseconds(from: start)
    }

    func currentSyncAnchor(
        completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void
    ) {
        completionHandler(Self.encode(sequenceLock.withLock { sequence }))
    }

    /// Queues a folder's withheld items and asks the system to come collect
    /// them. Only the first batch needs a signal; `moreComing` drives the rest.
    private func armRemainder(_ remainder: Remainder) {
        remainders.arm(remainder.folder, resumeAt: remainder.resumeAt)
        guard let manager else { return }
        manager.signalEnumerator(for: .workingSet) { error in
            guard let error else { return }
            // The folder is now showing a prefix that it claimed was complete,
            // and nothing is coming to correct it until Finder reopens it.
            ProviderLog.enumeration.error(
                "Could not signal the rest of \(remainder.folder.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    private func nextAnchor(after sequence: Int) -> NSFileProviderSyncAnchor {
        let next = sequenceLock.withLock { () -> Int in
            self.sequence = max(self.sequence, sequence) + 1
            return self.sequence
        }
        return Self.encode(next)
    }

    private struct AnchorPayload: Codable {
        let version: Int
        let sequence: Int
    }

    private struct Remainder {
        let folder: MTPItemID
        let resumeAt: Int
    }

    private struct ChunkResult {
        let items: [MTPItem]
        /// Set only when the container was reported short.
        let remainder: Remainder?
    }

    private static func firstChunk(
        of containerIdentifier: NSFileProviderItemIdentifier,
        backend: any MTPBackend,
        enumeratesDocument: Bool
    ) async throws -> ChunkResult {
        if containerIdentifier == .rootContainer {
            return ChunkResult(items: try await backend.rootItems(), remainder: nil)
        }

        if containerIdentifier == .workingSet {
            return ChunkResult(items: try await backend.workingSetItems(), remainder: nil)
        }

        // File Provider may keep an enumerator on a document as a change
        // subscription. Documents have no immediate children.
        if enumeratesDocument {
            return ChunkResult(items: [], remainder: nil)
        }

        guard let itemID = MTPItemID(fileProviderIdentifier: containerIdentifier.rawValue) else {
            throw FileProviderSupport.noSuchItem(containerIdentifier)
        }

        // Asked for at the size that decides whether this folder needs the
        // change feed at all. Reading further into a listing already in memory
        // is free, and a folder that ends inside it is reported whole.
        let chunk = try await backend.childrenPage(
            of: itemID,
            offset: 0,
            limit: completeFolderLimit
        )
        guard chunk.nextOffset != nil else {
            return ChunkResult(items: chunk.items, remainder: nil)
        }
        return ChunkResult(
            items: Array(chunk.items.prefix(firstChunkSize)),
            remainder: Remainder(folder: itemID, resumeAt: firstChunkSize)
        )
    }

    private static func encode(_ sequence: Int) -> NSFileProviderSyncAnchor {
        let payload = AnchorPayload(version: anchorVersion, sequence: sequence)
        // An anchor the system cannot read is worse than a stale one, so fall
        // back to empty rather than trapping; that reads as expired.
        return NSFileProviderSyncAnchor(rawValue: (try? JSONEncoder().encode(payload)) ?? Data())
    }

    private static func decode(_ anchor: NSFileProviderSyncAnchor) -> Int? {
        guard let payload = try? JSONDecoder().decode(
            AnchorPayload.self,
            from: anchor.rawValue
        ), payload.version == anchorVersion else {
            return nil
        }
        return payload.sequence
    }
}
