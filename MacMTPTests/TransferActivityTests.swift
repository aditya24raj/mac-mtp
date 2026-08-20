import Foundation
import XCTest

final class TransferActivityTests: XCTestCase {
    private var directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
    private let start = Date(timeIntervalSince1970: 1_000_000)

    override func setUpWithError() throws {
        directoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("TransferActivityTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    // MARK: - Reading what the extension wrote

    func testStoreRoundTripsOneReportPerDomain() throws {
        let store = makeStore()

        try store.write(makeReport(domain: "device.a", transfers: [makeTransfer(id: "1")]))
        try store.write(makeReport(domain: "device.b", transfers: [makeTransfer(id: "2")]))

        let loaded = store.loadReports().sorted { $0.domainIdentifier < $1.domainIdentifier }
        XCTAssertEqual(loaded.map(\.domainIdentifier), ["device.a", "device.b"])
        XCTAssertEqual(loaded[0].transfers.map(\.id), ["1"])
        XCTAssertEqual(loaded[1].transfers.map(\.id), ["2"])

        store.removeReport(forDomainIdentifier: "device.a")
        XCTAssertEqual(store.loadReports().map(\.domainIdentifier), ["device.b"])
    }

    func testStoreIgnoresUnreadableFiles() throws {
        let store = makeStore()
        try store.write(makeReport(domain: "device.a", transfers: [makeTransfer(id: "1")]))

        // A half-written or foreign file must not take the panel down with it;
        // the other domain's report is still perfectly readable.
        try Data("not json".utf8).write(
            to: directoryURL.appendingPathComponent("junk.json", isDirectory: false)
        )

        XCTAssertEqual(store.loadReports().map(\.domainIdentifier), ["device.a"])
    }

    func testAHostileDomainIdentifierStaysInsideTheTransfersDirectory() throws {
        let store = makeStore()

        // Domain identifiers are derived from a device's stable ID and contain
        // no separators today, but a file name is not the place to trust that.
        try store.write(makeReport(domain: "../../escaped", transfers: [makeTransfer(id: "1")]))

        let written = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual((try XCTUnwrap(written.first) as NSString).pathComponents.count, 1)
        XCTAssertEqual(store.loadReports().map(\.domainIdentifier), ["../../escaped"])
    }

    // MARK: - What the panel shows

    func testActivityDropsTransfersFromAProcessThatStoppedReporting() {
        let alive = makeReport(
            domain: "alive",
            heartbeat: start,
            transfers: [makeTransfer(id: "live")]
        )
        let abandoned = makeReport(
            domain: "abandoned",
            heartbeat: start.addingTimeInterval(-30),
            transfers: [makeTransfer(id: "stuck")]
        )

        let activity = MTPTransferActivity(reports: [alive, abandoned], now: start)

        // A download whose extension was killed is dropped rather than shown as
        // failed: nothing observed it fail, and a bar frozen at 40% is worse
        // than a row that disappears.
        XCTAssertEqual(activity.active.map(\.id), ["live"])
        XCTAssertTrue(activity.recent.isEmpty)
    }

    func testActivityKeepsFinishedTransfersFromASilentProcess() {
        // The extension is torn down as soon as it goes idle, so its last
        // heartbeat is always stale by the time anyone reads what it finished.
        let report = makeReport(
            domain: "device",
            heartbeat: start.addingTimeInterval(-30),
            transfers: [
                makeTransfer(id: "done", state: .completed, updatedAt: start.addingTimeInterval(-30))
            ]
        )

        let activity = MTPTransferActivity(reports: [report], now: start)

        XCTAssertTrue(activity.active.isEmpty)
        XCTAssertEqual(activity.recent.map(\.id), ["done"])
    }

    func testActivityForgetsFinishedTransfersOnceTheyAreOld() {
        let report = makeReport(
            domain: "device",
            heartbeat: start,
            transfers: [
                makeTransfer(
                    id: "ancient",
                    state: .completed,
                    updatedAt: start.addingTimeInterval(-MTPTransferReport.recentLifetime - 1)
                ),
                makeTransfer(id: "fresh", state: .completed, updatedAt: start),
            ]
        )

        let activity = MTPTransferActivity(reports: [report], now: start)

        XCTAssertEqual(activity.recent.map(\.id), ["fresh"])
    }

    func testAggregateProgressIgnoresTransfersWithNoKnownSize() {
        let report = makeReport(
            domain: "device",
            heartbeat: start,
            transfers: [
                makeTransfer(id: "sized", totalBytes: 1000, transferredBytes: 250),
                // Still waiting on its first byte. Counting it as an empty file
                // would drag the ring backwards the moment a copy is queued.
                makeTransfer(id: "unsized"),
            ]
        )

        let activity = MTPTransferActivity(reports: [report], now: start)

        XCTAssertEqual(activity.active.count, 2)
        XCTAssertEqual(activity.totalBytes, 1000)
        XCTAssertEqual(activity.fractionCompleted ?? 0, 0.25, accuracy: 0.0001)
    }

    func testFailuresAreFailuresOnly() {
        let report = makeReport(
            domain: "device",
            heartbeat: start,
            transfers: [
                makeTransfer(id: "failed", state: .failed, updatedAt: start),
                // Somebody pressed ✕, or the phone was unplugged. They know.
                makeTransfer(id: "cancelled", state: .cancelled, updatedAt: start),
                makeTransfer(id: "done", state: .completed, updatedAt: start),
            ]
        )

        let activity = MTPTransferActivity(reports: [report], now: start)

        XCTAssertEqual(activity.failures.map(\.id), ["failed"])
    }

    func testActivityIsEmptyWithoutReports() {
        let activity = MTPTransferActivity(reports: [], now: start)

        XCTAssertFalse(activity.isTransferring)
        XCTAssertNil(activity.fractionCompleted)
    }

    // MARK: - Rate and time remaining

    func testRateEstimatorSmoothsAcrossReports() {
        var estimator = MTPTransferRateEstimator(smoothing: 0.5)
        let identifier = "transfer"

        estimator.update(with: activity(bytes: 0, at: start))
        XCTAssertNil(estimator.bytesPerSecond(for: identifier), "One sample cannot be a rate")

        estimator.update(with: activity(bytes: 1_000_000, at: start.addingTimeInterval(1)))
        XCTAssertEqual(estimator.bytesPerSecond(for: identifier) ?? 0, 1_000_000, accuracy: 1)

        // Half the speed, half-weighted: the displayed rate follows the phone
        // down without snapping to every burst.
        estimator.update(with: activity(bytes: 1_500_000, at: start.addingTimeInterval(2)))
        XCTAssertEqual(estimator.bytesPerSecond(for: identifier) ?? 0, 750_000, accuracy: 1)
    }

    func testRateEstimatorIgnoresRepeatedReportsOfTheSameSample() {
        var estimator = MTPTransferRateEstimator()

        estimator.update(with: activity(bytes: 0, at: start))
        estimator.update(with: activity(bytes: 1_000_000, at: start.addingTimeInterval(1)))
        let established = estimator.bytesPerSecond(for: "transfer")

        // The reader polls faster than the reporter writes, so the same
        // snapshot arrives repeatedly. Dividing by no elapsed time here is what
        // would put an infinite rate on screen.
        estimator.update(with: activity(bytes: 1_000_000, at: start.addingTimeInterval(1)))

        XCTAssertEqual(estimator.bytesPerSecond(for: "transfer"), established)
    }

    func testTimeRemainingComesFromTheSmoothedRate() {
        var estimator = MTPTransferRateEstimator()
        estimator.update(with: activity(bytes: 0, at: start, total: 10_000_000))
        estimator.update(with: activity(bytes: 2_000_000, at: start.addingTimeInterval(1), total: 10_000_000))

        let entry = activity(bytes: 2_000_000, at: start.addingTimeInterval(1), total: 10_000_000).active[0]
        XCTAssertEqual(estimator.estimatedTimeRemaining(for: entry) ?? 0, 4, accuracy: 0.01)
    }

    func testRateEstimatorForgetsFinishedTransfers() {
        var estimator = MTPTransferRateEstimator()
        estimator.update(with: activity(bytes: 0, at: start))
        estimator.update(with: activity(bytes: 1_000_000, at: start.addingTimeInterval(1)))
        XCTAssertNotNil(estimator.bytesPerSecond(for: "transfer"))

        estimator.update(with: MTPTransferActivity())

        XCTAssertNil(estimator.bytesPerSecond(for: "transfer"))
    }

    // MARK: - What the extension writes

    func testReporterPublishesATransferBeforeItsFirstByte() throws {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        reporter.begin(itemName: "clip.mp4", totalBytes: 1024, id: "t1")
        reporter.waitForPendingWrites()

        let transfers = try XCTUnwrap(store.loadReports().first).transfers
        XCTAssertEqual(transfers.map(\.id), ["t1"])
        XCTAssertEqual(transfers[0].itemName, "clip.mp4")
        XCTAssertEqual(transfers[0].transferredBytes, 0)
        XCTAssertTrue(transfers[0].isActive)
    }

    func testReporterThrottlesProgressButNeverTheOutcome() throws {
        let store = makeStore()
        let clock = TestClock(start)
        let reporter = makeReporter(store: store, flushInterval: 1, clock: clock)

        reporter.begin(itemName: "clip.mp4", totalBytes: 1000, id: "t1")
        // libmtp calls back about 1700 times a second. Writing each one would
        // cost far more than the progress is worth.
        for sent in stride(from: UInt64(100), through: 500, by: 100) {
            clock.advance(0.1)
            reporter.update("t1", transferredBytes: sent, totalBytes: 1000)
        }
        reporter.waitForPendingWrites()

        XCTAssertEqual(try loadTransfer(from: store).transferredBytes, 0)

        clock.advance(1)
        reporter.update("t1", transferredBytes: 600, totalBytes: 1000)
        reporter.waitForPendingWrites()
        XCTAssertEqual(try loadTransfer(from: store).transferredBytes, 600)

        // A completion is a state change, not a sample, so it is never held.
        reporter.finish("t1", state: .completed)
        reporter.waitForPendingWrites()
        let finished = try loadTransfer(from: store)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertEqual(finished.transferredBytes, 1000, "A completed download reads as complete")
    }

    func testReporterPrefersTheSizeFromMetadataOverLibmtpsTotal() throws {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        reporter.begin(itemName: "clip.mp4", totalBytes: 1000, id: "t1")
        // libmtp reports the object size plus 16 bytes of PTP bulk header,
        // which would otherwise leave every finished file just short of 100%.
        reporter.update("t1", transferredBytes: 1016, totalBytes: 1016)
        reporter.waitForPendingWrites()

        let transfer = try loadTransfer(from: store)
        XCTAssertEqual(transfer.totalBytes, 1000)
        XCTAssertEqual(transfer.transferredBytes, 1000)
        XCTAssertEqual(transfer.fractionCompleted, 1)
    }

    func testReporterAdoptsLibmtpsTotalWhenMetadataHadNoSize() throws {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        reporter.begin(itemName: "clip.mp4", totalBytes: 0, id: "t1")
        reporter.update("t1", transferredBytes: 256, totalBytes: 2048)
        reporter.waitForPendingWrites()

        let transfer = try loadTransfer(from: store)
        XCTAssertEqual(transfer.totalBytes, 2048)
        XCTAssertEqual(transfer.transferredBytes, 256)
    }

    func testReporterEndsInFlightTransfersWhenTheExtensionGoesAway() throws {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        reporter.begin(itemName: "clip.mp4", totalBytes: 1000, id: "t1")
        reporter.update("t1", transferredBytes: 400, totalBytes: 1000)
        // The download dies with the process. Recording that beats leaving a
        // reader to age it out after ten seconds of visibly stuck progress.
        reporter.invalidate()
        reporter.waitForPendingWrites()

        XCTAssertEqual(try loadTransfer(from: store).state, .cancelled)
    }

    func testReporterKeepsOnlyTheNewestFinishedTransfers() throws {
        let store = makeStore()
        let clock = TestClock(start)
        let reporter = makeReporter(store: store, clock: clock)

        for index in 0..<(MTPTransferReport.recentLimit + 3) {
            clock.advance(1)
            reporter.begin(itemName: "file\(index)", totalBytes: 10, id: "t\(index)")
            reporter.finish("t\(index)", state: .completed)
        }
        reporter.waitForPendingWrites()

        let report = try XCTUnwrap(store.loadReports().first)
        XCTAssertEqual(report.transfers.count, MTPTransferReport.recentLimit)
        XCTAssertEqual(report.transfers.map(\.itemName).last, "file7")
    }

    func testReporterIgnoresUpdatesForTransfersItHasAlreadyFinished() throws {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        reporter.begin(itemName: "clip.mp4", totalBytes: 1000, id: "t1")
        reporter.finish("t1", state: .failed, detail: "The MTP device is unavailable.")
        // libmtp's callback can fire once more as the blocking call unwinds.
        reporter.update("t1", transferredBytes: 999, totalBytes: 1000)
        reporter.waitForPendingWrites()

        let transfer = try loadTransfer(from: store)
        XCTAssertEqual(transfer.state, .failed)
        XCTAssertEqual(transfer.failureDetail, "The MTP device is unavailable.")
        XCTAssertEqual(transfer.transferredBytes, 0)
    }

    func testReporterWritesNothingForADomainThatNeverTransfers() {
        let store = makeStore()
        let reporter = makeReporter(store: store)

        // The hidden placeholder domain is initialized like any other and never
        // downloads anything; it has no business in the panel's list.
        reporter.invalidate()
        reporter.waitForPendingWrites()

        XCTAssertTrue(store.loadReports().isEmpty)
    }

    // MARK: - Fixtures

    private func makeStore() -> MTPTransferActivityStore {
        MTPTransferActivityStore(
            directoryURL: directoryURL,
            notificationName: "test.mac-mtp.transfer-activity"
        )
    }

    private func makeReporter(
        store: MTPTransferActivityStore,
        flushInterval: TimeInterval = 0,
        clock: TestClock? = nil
    ) -> TransferReporter {
        TransferReporter(
            store: store,
            domainIdentifier: "device.test",
            deviceName: "Pixel 6a",
            flushInterval: flushInterval,
            // No heartbeat: these tests drive the clock themselves, and a timer
            // firing between assertions would rewrite the file under them.
            heartbeatInterval: nil,
            now: { clock?.now ?? Date() }
        )
    }

    /// A clock the reporter reads from its own queue while the test advances
    /// it, which is why it is locked rather than a plain `var`.
    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date

        init(_ date: Date) {
            self.date = date
        }

        var now: Date {
            lock.withLock { date }
        }

        func advance(_ interval: TimeInterval) {
            lock.withLock { date += interval }
        }
    }

    private func loadTransfer(from store: MTPTransferActivityStore) throws -> MTPTransferSnapshot {
        try XCTUnwrap(store.loadReports().first?.transfers.first)
    }

    private func makeReport(
        domain: String,
        heartbeat: Date? = nil,
        transfers: [MTPTransferSnapshot]
    ) -> MTPTransferReport {
        MTPTransferReport(
            domainIdentifier: domain,
            deviceName: "Pixel 6a",
            heartbeat: heartbeat ?? start,
            transfers: transfers
        )
    }

    private func makeTransfer(
        id: String,
        totalBytes: UInt64 = 0,
        transferredBytes: UInt64 = 0,
        state: MTPTransferSnapshot.State = .active,
        updatedAt: Date? = nil
    ) -> MTPTransferSnapshot {
        MTPTransferSnapshot(
            id: id,
            itemName: "\(id).mp4",
            totalBytes: totalBytes,
            transferredBytes: transferredBytes,
            startedAt: start,
            updatedAt: updatedAt ?? start,
            state: state
        )
    }

    private func activity(
        bytes: UInt64,
        at date: Date,
        total: UInt64 = 100_000_000
    ) -> MTPTransferActivity {
        MTPTransferActivity(
            active: [
                MTPTransferActivity.Entry(
                    snapshot: MTPTransferSnapshot(
                        id: "transfer",
                        itemName: "clip.mp4",
                        totalBytes: total,
                        transferredBytes: bytes,
                        startedAt: start,
                        updatedAt: date
                    ),
                    deviceName: "Pixel 6a"
                )
            ]
        )
    }
}
