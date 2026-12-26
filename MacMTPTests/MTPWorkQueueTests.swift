import XCTest

final class MTPWorkQueueTests: XCTestCase {
    func testAFolderOvertakesReadsThatAreAlreadyWaiting() {
        let order = run { submit in
            for index in 0..<20 { submit(.fileRead, "read\(index)") }
            submit(.folder, "folder")
        }
        XCTAssertEqual(order.first, "folder")
        XCTAssertEqual(Array(order.dropFirst()), (0..<20).map { "read\($0)" })
    }

    func testEachLaneKeepsArrivalOrderAndRunsEverythingOnce() {
        let order = run { submit in
            for index in 0..<200 {
                submit(.fileRead, "read\(index)")
                submit(.folder, "folder\(index)")
            }
        }
        XCTAssertEqual(order.count, 400)
        XCTAssertEqual(order.filter { $0.hasPrefix("read") }, (0..<200).map { "read\($0)" })
        XCTAssertEqual(order.filter { $0.hasPrefix("folder") }, (0..<200).map { "folder\($0)" })
    }

    func testAWaitingReadIsNotStarvedByContinuousFolderWork() {
        let order = run(foldersPerWaitingRead: 3) { submit in
            submit(.fileRead, "read0")
            submit(.fileRead, "read1")
            for index in 0..<8 { submit(.folder, "folder\(index)") }
        }
        XCTAssertEqual(order, [
            "folder0", "folder1", "folder2", "read0",
            "folder3", "folder4", "folder5", "read1",
            "folder6", "folder7",
        ])
    }

    /// Holds the queue while `submissions` runs, so everything is waiting
    /// before the first choice is made, then returns the order it ran in.
    private func run(
        foldersPerWaitingRead: Int = 1_000,
        submissions: ((MTPWorkQueue.Lane, String) -> Void) -> Void
    ) -> [String] {
        let queue = MTPWorkQueue(label: "test", foldersPerWaitingRead: foldersPerWaitingRead)
        let recorder = Recorder()
        let started = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        queue.async(.folder) {
            started.signal()
            gate.wait()
        }
        started.wait()
        submissions { lane, name in
            finished.enter()
            queue.async(lane) {
                recorder.append(name)
                finished.leave()
            }
        }
        gate.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        return recorder.names
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        var names: [String] { lock.withLock { recorded } }
        func append(_ name: String) { lock.withLock { recorded.append(name) } }
    }
}
