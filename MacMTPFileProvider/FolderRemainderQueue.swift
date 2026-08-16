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
        /// How many items the next batch for this folder should carry. Held per
        /// folder rather than derived, because two folders can be filling at
        /// once and each is a different distance into its own ramp.
        var batchSize: Int
    }

    struct Pending {
        let folder: MTPItemID
        let resumeAt: Int
        let batchSize: Int
    }

    var isEmpty: Bool {
        lock.withLock { order.isEmpty }
    }

    /// Records that `folder` was reported with items before `resumeAt` only,
    /// and that its next batch should carry `batchSize` of them. A folder
    /// already queued restarts from the new offset and the opening batch size,
    /// because a fresh enumeration has just replaced what Finder is showing.
    func arm(_ folder: MTPItemID, resumeAt: Int, batchSize: Int) {
        lock.withLock {
            let fill = Fill(resumeAt: resumeAt, batchSize: batchSize)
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
                batchSize: fill.batchSize
            )
        }
    }

    /// Moves `folder` on to `resumeAt` with `nextBatchSize` to follow, or
    /// retires it when the listing is exhausted. Rotating it to the back of the
    /// queue keeps one enormous folder from starving another that is also
    /// filling.
    func advance(_ folder: MTPItemID, resumeAt: Int?, nextBatchSize: Int = 0) {
        lock.withLock {
            order.removeAll { $0 == folder }
            guard let resumeAt else {
                fills.removeValue(forKey: folder)
                return
            }
            fills[folder] = Fill(resumeAt: resumeAt, batchSize: nextBatchSize)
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
