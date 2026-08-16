@preconcurrency import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    /// Bumped whenever the anchor payload changes shape, so anchors handed out
    /// by an older build expire instead of being misread.
    private static let anchorVersion = 6
    /// How many items a folder's first enumeration reports before it claims to
    /// have finished.
    ///
    /// fileproviderd commits the pass as a unit and Finder draws nothing until
    /// it has, so this number, not the folder's size, is what the window waits
    /// on. It is charged at the expensive rate: an item recorded by an
    /// enumeration goes through materialization at user-initiated priority,
    /// measured at roughly 50 ms each against roughly 3 ms for the same item
    /// arriving later as a change. A hundred of them kept a camera folder blank
    /// for five seconds after its contents had already been read.
    ///
    /// So this wants to be barely enough to prove the folder is not empty.
    /// Everything else belongs on the cheap path. Ten read as a folder that
    /// held ten things; five reads as a folder that has started arriving.
    private static let firstChunkSize = 5
    /// The batches that follow the opening chunk, in order, before doubling
    /// takes over, and the size doubling is allowed to reach.
    ///
    /// A batch costs a fixed round trip through fileproviderd plus roughly 3 ms
    /// an item, so a large batch is cheaper per item and a small one comes back
    /// sooner. Cheapest-per-item put five items on screen and then held them
    /// there for the best part of a second while the next 250 committed, which
    /// reads as a stalled window rather than a filling one. Doubling from ten
    /// was still too coarse to watch.
    ///
    /// Opening with single items buys the one thing that matters at the start,
    /// which is visible movement: the count ticks up six times in under a
    /// second, and by the time anyone reads it as filling rather than stuck the
    /// size has grown into the range where it is efficient. What this costs is
    /// round trips, a few hundred milliseconds spread across a fill.
    ///
    /// The cap is what the fill spends most of its time at, so it is really a
    /// choice of repaint interval. Measured against a Pixel 6a's camera folder,
    /// a batch comes back in about 50 ms plus 4 ms an item, which put a cap of
    /// 250 at a repaint every second: the opening raced and then the rest of
    /// the folder arrived in six visible steps. A hundred repaints roughly
    /// every 450 ms and costs about half a second more across two thousand
    /// items, nearly all of it extra round trips.
    private static let openingBatchSizes = [1, 2, 3, 4, 5, 5]
    private static let maximumBatchSize = 100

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
                    limit: Self.batchSize(at: pending.batchIndex)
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

    /// How many items the `index`th batch of a fill carries: the opening
    /// sequence, then doubling from its last value up to the cap.
    private static func batchSize(at index: Int) -> Int {
        if index < openingBatchSizes.count {
            return openingBatchSizes[index]
        }
        var size = openingBatchSizes.last ?? 1
        for _ in openingBatchSizes.count...index {
            size = min(maximumBatchSize, size * 2)
        }
        return size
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

        let chunk = try await backend.childrenPage(of: itemID, offset: 0, limit: firstChunkSize)
        return ChunkResult(
            items: chunk.items,
            remainder: chunk.nextOffset.map { Remainder(folder: itemID, resumeAt: $0) }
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
