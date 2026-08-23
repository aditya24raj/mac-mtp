import Foundation

/// What each browsed folder still owes Finder: items its first enumeration was
/// deliberately reported short by, and a re-read for a folder that was served
/// from a listing already known to be out of date.
///
/// A folder's own enumerator cannot deliver either: a replicated provider is
/// only asked for changes through the working set, and that is a different
/// enumerator instance. This queue is the hand-off between them, so it belongs
/// to the extension rather than to either enumerator.
///
/// The state is in-memory only. Losing it on relaunch means a folder that was
/// mid-fill is filled again from the top the next time Finder opens it, which
/// is the same work the cold path already does.
final class FolderRemainderQueue: @unchecked Sendable {
    private struct Work {
        /// Where the folder's listing resumes, or `nil` once everything it was
        /// reported short by has been handed over.
        var resumeAt: Int?
        /// Whether the snapshot those items came from was already stale when it
        /// was served, and so owes the device a re-read.
        var needsRefresh: Bool

        var isSettled: Bool { resumeAt == nil && !needsRefresh }
    }

    private let lock = NSLock()
    private var lastBatchCompletion: DispatchTime?
    private var workByFolder: [MTPItemID: Work] = [:]
    /// Folders are topped up oldest-first so that a second folder opened during
    /// a long fill still starts arriving instead of queueing behind all of it.
    private var order: [MTPItemID] = []

    struct Pending {
        let folder: MTPItemID
        /// Set when the next thing owed is more of the folder's current
        /// listing. A pending entry with no offset is owed a re-read instead.
        let resumeAt: Int?
        let needsRefresh: Bool
    }

    var isEmpty: Bool {
        lock.withLock { order.isEmpty }
    }

    /// Records what `folder` owes after an enumeration of it.
    ///
    /// A folder already queued is overwritten rather than merged, because the
    /// enumeration that calls this has just replaced what Finder is showing and
    /// is therefore the authority on both halves.
    func arm(_ folder: MTPItemID, resumeAt: Int?, needsRefresh: Bool = false) {
        lock.withLock {
            // Nothing was owed, so no batch is pending and whatever the last
            // one finished at belongs to a fill that is over. Carrying it made
            // the first batch of a new folder report the gap since the previous
            // folder as though the system had stalled for seven seconds.
            if order.isEmpty {
                lastBatchCompletion = nil
            }
            let work = Work(resumeAt: resumeAt, needsRefresh: needsRefresh)
            guard !work.isSettled else {
                // This enumeration owes nothing, which retires anything an
                // earlier one left behind for the same folder.
                workByFolder.removeValue(forKey: folder)
                order.removeAll { $0 == folder }
                return
            }
            if workByFolder.updateValue(work, forKey: folder) == nil {
                order.append(folder)
            }
        }
    }

    /// Records that the device changed `folder` under us, without disturbing a
    /// fill already in progress.
    ///
    /// `arm` overwrites deliberately: the enumeration calling it has just
    /// replaced what Finder shows and is the authority on both halves. A device
    /// event is not. It knows the listing is wrong and nothing about how much
    /// of it Finder has been handed, so dropping a `resumeAt` here would strand
    /// a large folder part-filled — the re-read that followed would report only
    /// what the *device* changed, and the withheld items, which were never news
    /// to the device, would never arrive.
    func armRefresh(_ folder: MTPItemID) {
        lock.withLock {
            if order.isEmpty {
                lastBatchCompletion = nil
            }
            var work = workByFolder[folder] ?? Work(resumeAt: nil, needsRefresh: false)
            work.needsRefresh = true
            if workByFolder.updateValue(work, forKey: folder) == nil {
                order.append(folder)
            }
        }
    }

    func next() -> Pending? {
        lock.withLock {
            guard let folder = order.first, let work = workByFolder[folder] else {
                return nil
            }
            return Pending(
                folder: folder,
                resumeAt: work.resumeAt,
                needsRefresh: work.needsRefresh
            )
        }
    }

    /// Moves `folder` on to `resumeAt` after a batch of its listing was handed
    /// over, or on to whatever else it owes when the listing is exhausted.
    /// Rotating it to the back of the queue keeps one enormous folder from
    /// starving another that is also filling.
    func advance(_ folder: MTPItemID, resumeAt: Int?) {
        lock.withLock {
            guard var work = workByFolder[folder] else { return }
            work.resumeAt = resumeAt
            requeueLocked(folder, work: work)
        }
    }

    /// Retires the re-read `folder` owed. Anything it still owes of its current
    /// listing is dropped with it: those items came from the snapshot the
    /// re-read has just replaced.
    func finishRefresh(_ folder: MTPItemID) {
        lock.withLock {
            workByFolder.removeValue(forKey: folder)
            order.removeAll { $0 == folder }
        }
    }

    func removeAll() {
        lock.withLock {
            workByFolder.removeAll()
            order.removeAll()
            lastBatchCompletion = nil
        }
    }

    /// How long the system took to come back after the last batch handed off,
    /// or `nil` at the start of a fill.
    ///
    /// This lives here rather than on an enumerator because the system does not
    /// keep one alive across a fill: held per instance it read as the start of
    /// a fill every single time.
    func idleMilliseconds(before entry: DispatchTime) -> Int? {
        lock.withLock {
            lastBatchCompletion.map {
                Int((entry.uptimeNanoseconds &- $0.uptimeNanoseconds) / 1_000_000)
            }
        }
    }

    func recordBatchCompletion() {
        lock.withLock { lastBatchCompletion = .now() }
    }

    private func requeueLocked(_ folder: MTPItemID, work: Work) {
        order.removeAll { $0 == folder }
        guard !work.isSettled else {
            workByFolder.removeValue(forKey: folder)
            return
        }
        workByFolder[folder] = work
        order.append(folder)
    }
}
