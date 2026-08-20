import Foundation
import XCTest

/// Covers what a folder's first paint waits on that can be measured without a
/// phone. For now that is what the single USB queue lets overtake what.
final class FirstPaintTests: XCTestCase {

    // MARK: - What overtakes what on the one USB queue

    func testAnInteractiveRequestOvertakesDeferrableWorkAlreadyQueued() {
        let scheduler = MTPUSBScheduler(queue: DispatchQueue(label: "test.usb.lanes"))
        let order = OrderRecorder()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "every operation ran")
        finished.expectedFulfillmentCount = 4

        // Holds the scheduler so the rest queue behind it. This is the situation
        // the lanes are for: a screenful of previews outstanding at the moment a
        // folder is opened.
        scheduler.enqueue(lane: .deferrable) {
            order.record("preview-in-flight")
            started.signal()
            release.wait()
            finished.fulfill()
        }
        started.wait()

        for index in 0..<2 {
            scheduler.enqueue(lane: .deferrable) {
                order.record("preview-\(index)")
                finished.fulfill()
            }
        }
        scheduler.enqueue(lane: .interactive) {
            order.record("folder-listing")
            finished.fulfill()
        }

        release.signal()
        wait(for: [finished], timeout: 5)

        XCTAssertEqual(
            order.values,
            ["preview-in-flight", "folder-listing", "preview-0", "preview-1"],
            "an opened folder waits for the operation in flight, never for the backlog"
        )
    }

    /// The drain hands off between "still running" and "nothing left" under a
    /// lock, and a lost wake-up there would strand an operation forever rather
    /// than merely reorder one.
    func testEveryQueuedOperationRunsExactlyOnceWhileLanesInterleave() {
        let scheduler = MTPUSBScheduler(queue: DispatchQueue(label: "test.usb.handoff"))
        let order = OrderRecorder()
        let operations = 200
        let finished = expectation(description: "every operation ran")
        finished.expectedFulfillmentCount = operations

        DispatchQueue.concurrentPerform(iterations: operations) { index in
            scheduler.enqueue(lane: index.isMultiple(of: 2) ? .interactive : .deferrable) {
                order.record("op-\(index)")
                finished.fulfill()
            }
        }

        wait(for: [finished], timeout: 10)
        XCTAssertEqual(Set(order.values).count, operations)
    }
}

private final class OrderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var values: [String] { lock.withLock { recorded } }

    func record(_ value: String) {
        lock.withLock { recorded.append(value) }
    }
}
