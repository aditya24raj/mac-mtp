import Dispatch
import Foundation

/// The serial USB queue, with folder work served ahead of waiting file reads.
///
/// A copy keeps many reads queued, and in arrival order a folder waited behind
/// all of them. Nothing running is interrupted: priority only decides what
/// starts next. See Docs/Measurements.md#usb-serialization.
final class MTPWorkQueue: @unchecked Sendable {
    enum Lane: Sendable {
        /// Listings, connection and handle bookkeeping.
        case folder
        /// File contents, and the handle checks made for them.
        case fileRead
    }

    typealias Work = @Sendable () -> Void

    private let queue: DispatchQueue
    private let foldersPerWaitingRead: Int
    private let lock = NSLock()
    private var folderWork = FIFO()
    private var readWork = FIFO()
    private var foldersSinceRead = 0

    init(label: String, foldersPerWaitingRead: Int = MTPTuning.folderOperationsPerWaitingRead) {
        queue = DispatchQueue(label: label, qos: .userInitiated)
        self.foldersPerWaitingRead = foldersPerWaitingRead
    }

    func async(_ lane: Lane, _ work: @escaping Work) {
        lock.withLock {
            switch lane {
            case .folder: folderWork.append(work)
            case .fileRead: readWork.append(work)
            }
        }
        // One block per item, but each takes whatever is most urgent when its
        // turn comes rather than the item it was submitted with.
        queue.async { self.next()?() }
    }

    private func next() -> Work? {
        lock.withLock {
            // An indexer can list folders without pause, so a waiting read
            // still gets a turn after a bounded run of folder work.
            let readIsDue = !readWork.isEmpty && foldersSinceRead >= foldersPerWaitingRead
            if !readIsDue, let work = folderWork.popFirst() {
                foldersSinceRead = readWork.isEmpty ? 0 : foldersSinceRead + 1
                return work
            }
            foldersSinceRead = 0
            return readWork.popFirst()
        }
    }

    /// Avoids shifting the whole array on every removal.
    private struct FIFO {
        private var items: [Work?] = []
        private var head = 0

        var isEmpty: Bool { head == items.count }

        mutating func append(_ work: @escaping Work) { items.append(work) }

        mutating func popFirst() -> Work? {
            guard !isEmpty else { return nil }
            let work = items[head]
            items[head] = nil
            head += 1
            if isEmpty {
                items.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 64, head * 2 >= items.count {
                items.removeFirst(head)
                head = 0
            }
            return work
        }
    }
}
