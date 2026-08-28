import XCTest

@MainActor
final class SerialGateTests: XCTestCase {
    /// The property the domain controller depends on: two operations that both
    /// suspend never overlap. Without it, adding a domain and removing one can
    /// interleave, and a teardown re-adds the phone it is halfway through
    /// removing.
    func testOperationsDoNotOverlap() async {
        let gate = SerialGate()
        let log = Log()

        // Started as separate tasks rather than a task group: eight callers
        // arriving at once is the shape this has to survive.
        var runs: [Task<Void, Never>] = []
        for index in 0..<8 {
            runs.append(Task { @MainActor in
                await gate.run {
                    log.append("enter\(index)")
                    // Two suspension points, so an unserialized gate has every
                    // opportunity to interleave.
                    await Task.yield()
                    try? await Task.sleep(for: .milliseconds(1))
                    log.append("leave\(index)")
                }
            })
        }
        for run in runs {
            await run.value
        }

        let entries = log.entries
        XCTAssertEqual(entries.count, 16)
        for pair in stride(from: 0, to: entries.count, by: 2) {
            let opened = entries[pair].dropFirst("enter".count)
            let closed = entries[pair + 1].dropFirst("leave".count)
            XCTAssertTrue(entries[pair].hasPrefix("enter"), "out of order at \(pair): \(entries)")
            XCTAssertEqual(opened, closed, "operation \(opened) was interrupted: \(entries)")
        }
    }

    /// `run` returns only once its own block has finished, which is what lets
    /// the quit path wait for a teardown rather than poll for one.
    func testRunWaitsForItsOwnBlock() async {
        let gate = SerialGate()
        var finished = false
        await gate.run {
            try? await Task.sleep(for: .milliseconds(5))
            finished = true
        }
        XCTAssertTrue(finished)
    }

    /// A block queued behind another still runs, and runs after it. This is the
    /// case the polling mutex used to give up on after five seconds.
    func testLaterWorkRunsAfterEarlierWork() async {
        let gate = SerialGate()
        let log = Log()

        async let first: Void = gate.run {
            try? await Task.sleep(for: .milliseconds(20))
            log.append("first")
        }
        // Yield so `first` is certainly the tail before `second` chains onto it.
        await Task.yield()
        async let second: Void = gate.run { log.append("second") }

        _ = await (first, second)
        XCTAssertEqual(log.entries, ["first", "second"])
    }

    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func append(_ entry: String) { lock.withLock { storage.append(entry) } }
        var entries: [String] { lock.withLock { storage } }
    }
}
