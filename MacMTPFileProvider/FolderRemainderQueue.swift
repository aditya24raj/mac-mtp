import Foundation

/// Folders whose first enumeration was deliberately reported short, and where
/// each one's listing resumes.
///
/// A folder's own enumerator cannot deliver the rest itself: a replicated
/// provider is only asked for changes through the working set, and that is a
/// different enumerator instance. This queue is the hand-off between them, so
/// it belongs to the extension rather than to either enumerator.
///
/// The state is in-memory only. Losing it on relaunch means a folder that was
/// mid-fill is filled again from the top the next time Finder opens it, which
/// is the same work the cold path already does.
final class FolderRemainderQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBatchCompletion: DispatchTime?
    private var fills: [MTPItemID: Fill] = [:]
    /// Folders are topped up oldest-first so that a second folder opened during
    /// a long fill still starts arriving instead of queueing behind all of it.
    private var order: [MTPItemID] = []

    private struct Fill {
        var resumeAt: Int
        /// How many batches this folder has already had. Held per folder
        /// because two folders can be filling at once and each is a different
        /// distance into its own ramp. What that position means in items is the
        /// caller's business; this only counts.
        var batchIndex: Int
    }

    struct Pending {
        let folder: MTPItemID
        let resumeAt: Int
        let batchIndex: Int
    }

    var isEmpty: Bool {
        lock.withLock { order.isEmpty }
    }

    /// Records that `folder` was reported with items before `resumeAt` only.
    /// A folder already queued restarts from the new offset and the start of
    /// the ramp, because a fresh enumeration has just replaced what Finder is
    /// showing.
    func arm(_ folder: MTPItemID, resumeAt: Int) {
        lock.withLock {
            // Nothing was owed, so no batch is pending and whatever the last
            // one finished at belongs to a fill that is over. Carrying it made
            // the first batch of a new folder report the gap since the previous
            // folder as though the system had stalled for seven seconds.
            if order.isEmpty {
                lastBatchCompletion = nil
            }
            let fill = Fill(resumeAt: resumeAt, batchIndex: 0)
            if fills.updateValue(fill, forKey: folder) == nil {
                order.append(folder)
            }
        }
    }

    func next() -> Pending? {
        lock.withLock {
            guard let folder = order.first, let fill = fills[folder] else { return nil }
            return Pending(
                folder: folder,
                resumeAt: fill.resumeAt,
                batchIndex: fill.batchIndex
            )
        }
    }

    /// Moves `folder` one batch further on, or retires it when the listing is
    /// exhausted. Rotating it to the back of the queue keeps one enormous
    /// folder from starving another that is also filling.
    func advance(_ folder: MTPItemID, resumeAt: Int?) {
        lock.withLock {
            let batchIndex = (fills[folder]?.batchIndex ?? -1) + 1
            order.removeAll { $0 == folder }
            guard let resumeAt else {
                fills.removeValue(forKey: folder)
                return
            }
            fills[folder] = Fill(resumeAt: resumeAt, batchIndex: batchIndex)
            order.append(folder)
        }
    }

    func removeAll() {
        lock.withLock {
            fills.removeAll()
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
}
