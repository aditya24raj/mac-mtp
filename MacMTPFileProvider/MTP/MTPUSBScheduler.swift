import Dispatch
import Foundation

/// Runs work one operation at a time, letting an interactive request overtake
/// deferrable ones that are already waiting.
///
/// A device has one MTP session and libmtp's handle is not thread-safe, so every
/// operation for a domain is serialized whatever this does. Order is the only
/// freedom left, and plain FIFO spends it badly: Finder asks for thumbnails a
/// screenful at a time and each costs about 13 ms, so a folder opened while a
/// previous folder's previews were still draining waited behind every one of
/// them before its own child list started. That wait was proportional to however
/// many previews happened to be outstanding.
///
/// With lanes it is one operation, because a blocking libmtp call cannot be
/// preempted once it has started. The backlog is what this removes, not the call
/// in front of it.
final class MTPUSBScheduler: @unchecked Sendable {
    enum Lane {
        /// Someone is waiting on it: enumeration, a metadata lookup, a transfer.
        case interactive
        /// A preview. Delaying one costs a generic icon that the next
        /// enumeration corrects, which is why it is the lane that yields.
        case deferrable
    }

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var interactive: [() -> Void] = []
    private var deferrable: [() -> Void] = []
    private var isDraining = false

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    /// Queues `work` in `lane`, starting a drain if nothing is running one.
    func enqueue(lane: Lane, _ work: @escaping () -> Void) {
        let startsDrain = lock.withLock { () -> Bool in
            switch lane {
            case .interactive:
                interactive.append(work)
            case .deferrable:
                deferrable.append(work)
            }
            guard !isDraining else { return false }
            isDraining = true
            return true
        }
        guard startsDrain else { return }
        queue.async { self.drain() }
    }

    /// Runs queued work until both lanes are empty. Only one of these is ever
    /// live, which is what keeps the single MTP session serialized.
    private func drain() {
        while let work = nextWork() {
            work()
        }
    }

    private func nextWork() -> (() -> Void)? {
        lock.withLock {
            if !interactive.isEmpty {
                return interactive.removeFirst()
            }
            if !deferrable.isEmpty {
                return deferrable.removeFirst()
            }
            // Nothing is left, so the next caller has to start a fresh drain.
            isDraining = false
            return nil
        }
    }
}
