@preconcurrency import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    /// Bumped whenever the anchor payload changes shape, so anchors handed out
    /// by an older build expire instead of being misread.
    private static let anchorVersion = 6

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
                // Recorded before the pass is declared finished, so there is no
                // window in which the system can come asking for changes and be
                // told this folder owes nothing.
                self?.recordRemainder(result)
                // Reported as the end of the enumeration even when the folder
                // holds more. Finder cannot show a partial pass, so the pass has
                // to end for anything to appear; the withheld items are owed
                // through the working set instead.
                observer.value.finishEnumerating(upTo: nil)
                ProviderLog.enumeration.info(
                    "Enumerated \(items.count) stable items for \(containerIdentifier.rawValue, privacy: .public) in \(Self.milliseconds(since: start)) ms"
                )
                // Asked for only once the pass has landed, so the withheld
                // items are additions to a folder Finder has already drawn.
                self?.signalRemainder(result)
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
        guard containerIdentifier == .workingSet, let owed = remainders.next() else {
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
                if let resumeAt = owed.debt.resumeAt {
                    try await Self.streamMore(
                        of: owed.folder,
                        resumeAt: resumeAt,
                        backend: backend,
                        remainders: remainders,
                        observer: observer.value,
                        entry: entry,
                        idle: idle
                    )
                } else {
                    try await Self.refresh(
                        owed.folder,
                        backend: backend,
                        remainders: remainders,
                        observer: observer.value,
                        entry: entry,
                        idle: idle
                    )
                }
                try Task.checkCancellation()
                // `moreComing` makes the system come straight back for the next
                // batch, so folders keep filling without another signal.
                observer.value.finishEnumeratingChanges(
                    upTo: self?.nextAnchor(after: sequence) ?? Self.encode(sequence + 1),
                    moreComing: !remainders.isEmpty
                )
                remainders.recordBatchCompletion()
            } catch is CancellationError {
                ProviderLog.enumeration.debug(
                    "Cancelled change enumeration for \(containerIdentifier.rawValue, privacy: .public)"
                )
            } catch {
                // The folder keeps whatever it already shows. Retiring it stops
                // a folder that cannot be read from blocking every other one
                // behind it in the queue.
                remainders.finishRefresh(owed.folder)
                ProviderLog.enumeration.error(
                    "Could not deliver what \(owed.folder.rawValue, privacy: .public) owed: \(error.localizedDescription, privacy: .public)"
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

    /// Hands over one more batch of a folder that was reported short.
    private static func streamMore(
        of folder: MTPItemID,
        resumeAt: Int,
        backend: any MTPBackend,
        remainders: FolderRemainderQueue,
        observer: NSFileProviderChangeObserver,
        entry: DispatchTime,
        idle: Int?
    ) async throws {
        // Never offset zero, so this reads the same folder snapshot the first
        // chunk came from rather than starting a fresh device read partway
        // through filling the window.
        let batch = try await backend.childrenPage(
            of: folder,
            offset: resumeAt,
            limit: MTPTuning.changeBatchSize
        )
        try Task.checkCancellation()
        remainders.advance(folder, resumeAt: batch.nextOffset)
        if !batch.items.isEmpty {
            observer.didUpdate(batch.items.map(FileProviderItem.init(model:)))
        }
        ProviderLog.enumeration.info(
            "Streamed \(batch.items.count) more items of \(folder.rawValue, privacy: .public), resuming at \(batch.nextOffset ?? -1, privacy: .public): \(Self.milliseconds(since: entry), privacy: .public) ms of work, \(idle ?? -1, privacy: .public) ms waiting for the system"
        )
    }

    /// Re-reads a folder that was served from a listing already out of date and
    /// corrects what Finder is showing.
    ///
    /// This is the half of the trade that makes serving a stale listing honest:
    /// the folder paints immediately from what was already known, and the
    /// device read that would have been waited on arrives here instead. Unlike
    /// a fill, this touches the device, so it is retired whether or not it
    /// found anything.
    private static func refresh(
        _ folder: MTPItemID,
        backend: any MTPBackend,
        remainders: FolderRemainderQueue,
        observer: NSFileProviderChangeObserver,
        entry: DispatchTime,
        idle: Int?
    ) async throws {
        let changes = try await backend.refreshListing(of: folder)
        try Task.checkCancellation()
        remainders.finishRefresh(folder)
        if !changes.changed.isEmpty {
            observer.didUpdate(changes.changed.map(FileProviderItem.init(model:)))
        }
        if !changes.removed.isEmpty {
            observer.didDeleteItems(
                withIdentifiers: changes.removed.map {
                    NSFileProviderItemIdentifier($0.fileProviderIdentifier)
                }
            )
        }
        ProviderLog.enumeration.info(
            "Re-read \(folder.rawValue, privacy: .public): \(changes.changed.count, privacy: .public) changed, \(changes.removed.count, privacy: .public) gone, \(Self.milliseconds(since: entry), privacy: .public) ms of work, \(idle ?? -1, privacy: .public) ms waiting for the system"
        )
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

    /// Queues what this enumeration left owing: items it withheld, a re-read of
    /// the folder it served stale, or both. Both halves are recorded together
    /// because this pass has just replaced what Finder is showing and is the
    /// only authority on either — see Docs/Measurements.md#debt-is-armed-by-the-enumeration.
    private func recordRemainder(_ result: ChunkResult) {
        guard let folder = result.folder else { return }
        remainders.arm(folder, resumeAt: result.resumeAt, needsRefresh: result.isStale)
    }

    /// Asks the system to come and collect what `recordRemainder` queued. Only
    /// the first batch needs a signal; `moreComing` drives the rest.
    private func signalRemainder(_ result: ChunkResult) {
        guard let folder = result.folder, result.resumeAt != nil || result.isStale else {
            return
        }
        guard let manager else { return }
        manager.signalEnumerator(for: .workingSet) { error in
            guard let error else { return }
            // The folder is now showing a prefix that it claimed was complete,
            // or a listing known to be out of date, and nothing is coming to
            // correct it until Finder reopens it.
            ProviderLog.enumeration.error(
                "Could not signal what \(folder.rawValue, privacy: .public) still owes: \(error.localizedDescription, privacy: .public)"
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

    private struct ChunkResult {
        let items: [MTPItem]
        /// The folder these came from. Absent for the roots, which are served
        /// from memory and can owe nothing.
        let folder: MTPItemID?
        /// Where the folder's listing resumes, set only when this pass reported
        /// the folder short.
        let resumeAt: Int?
        /// Set when these items came from a folder read old enough that the
        /// backend wants it re-read.
        let isStale: Bool

        init(
            items: [MTPItem],
            folder: MTPItemID? = nil,
            resumeAt: Int? = nil,
            isStale: Bool = false
        ) {
            self.items = items
            self.folder = folder
            self.resumeAt = resumeAt
            self.isStale = isStale
        }
    }

    private static func firstChunk(
        of containerIdentifier: NSFileProviderItemIdentifier,
        backend: any MTPBackend,
        enumeratesDocument: Bool
    ) async throws -> ChunkResult {
        if containerIdentifier == .rootContainer {
            return ChunkResult(items: try await backend.rootItems())
        }

        if containerIdentifier == .workingSet {
            return ChunkResult(items: try await backend.workingSetItems())
        }

        // File Provider may keep an enumerator on a document as a change
        // subscription. Documents have no immediate children.
        if enumeratesDocument {
            return ChunkResult(items: [])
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
            limit: MTPTuning.completeFolderLimit
        )
        guard chunk.nextOffset != nil else {
            return ChunkResult(items: chunk.items, folder: itemID, isStale: chunk.isStale)
        }
        return ChunkResult(
            items: Array(chunk.items.prefix(MTPTuning.firstChunkSize)),
            folder: itemID,
            resumeAt: MTPTuning.firstChunkSize,
            isStale: chunk.isStale
        )
    }

    /// An anchor is a version and a counter, written as `6:42`. Anything this
    /// build cannot read — an anchor from an older version included — decodes
    /// to `nil`, which the caller reports as expired so Finder re-reads rather
    /// than being stranded on a listing it can no longer reason about.
    private static func encode(_ sequence: Int) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(rawValue: Data("\(anchorVersion):\(sequence)".utf8))
    }

    private static func decode(_ anchor: NSFileProviderSyncAnchor) -> Int? {
        let parts = String(decoding: anchor.rawValue, as: UTF8.self).split(separator: ":")
        guard parts.count == 2, Int(parts[0]) == anchorVersion else { return nil }
        return Int(parts[1])
    }
}
