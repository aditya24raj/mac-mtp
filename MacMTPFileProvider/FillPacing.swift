import Dispatch
import Foundation

/// How long the system takes to come back for the next batch of a folder that
/// is filling.
///
/// Pure instrumentation: nothing here decides anything, and deleting it would
/// change no behaviour. It exists because a filling folder repaints roughly
/// every 700 ms and the question "whose 700 ms is it" has to be answerable —
/// the work each batch does is an in-memory slice of a folder already read, so
/// anything else is the system taking its time to come back. Without the two
/// numbers side by side in the log, tuning the batch size is guessing.
///
/// It lives beside `FolderRemainderQueue` rather than inside it because the
/// queue's job is who owes what, and it lives outside the enumerator because
/// the system does not keep one alive across a fill — held per instance it
/// read as the start of a fill every single time.
///
/// `reset()` is called from inside `FolderRemainderQueue`'s own lock. That is
/// safe because nothing here calls outward — there is no path that takes these
/// two locks in the other order — and it must stay that way.
final class FillPacing: @unchecked Sendable {
    private let lock = NSLock()
    private var lastBatchCompletion: DispatchTime?

    /// How long the system took to come back after the last batch handed off,
    /// or `nil` at the start of a fill.
    func idleMilliseconds(before entry: DispatchTime) -> Int? {
        lock.withLock {
            lastBatchCompletion.map { entry.milliseconds(since: $0) }
        }
    }

    func recordBatchCompletion() {
        lock.withLock { lastBatchCompletion = .now() }
    }

    /// Forgets the last hand-off, because a fill is starting rather than
    /// continuing.
    ///
    /// Whatever the previous batch finished at belongs to a fill that is over.
    /// Carrying it made the first batch of a new folder report the gap since
    /// the previous folder as though the system had stalled for seven seconds.
    func reset() {
        lock.withLock { lastBatchCompletion = nil }
    }
}
