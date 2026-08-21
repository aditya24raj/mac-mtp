import Foundation
import XCTest

final class TransferRowHoldTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func entry(
        _ id: String,
        state: MTPTransferSnapshot.State = .active,
        totalBytes: UInt64 = 100,
        transferredBytes: UInt64 = 40,
        startedAt: Date? = nil
    ) -> MTPTransferActivity.Entry {
        MTPTransferActivity.Entry(
            snapshot: MTPTransferSnapshot(
                id: id,
                itemName: id + ".jpg",
                totalBytes: totalBytes,
                transferredBytes: transferredBytes,
                startedAt: startedAt ?? start,
                state: state
            ),
            deviceName: "Pixel"
        )
    }

    /// Finder asks for several files at once and the USB path serializes them,
    /// so the reports carry transfers that have not started. Drawing a row for
    /// each is what put a second row on screen and made the window jump as the
    /// queue drained and refilled.
    func testOnlyTheTransferActuallyMovingBytesGetsARow() {
        var hold = TransferRowHold()
        let moving = entry("a", transferredBytes: 40)
        let queued = entry("b", transferredBytes: 0, startedAt: start + 0.01)

        hold.update(with: MTPTransferActivity(active: [moving, queued]), now: start)

        XCTAssertEqual(hold.rows.map(\.id), ["a"])
    }

    /// Nothing has moved yet at the start of a copy; the oldest is the one the
    /// queue is about to reach.
    func testBeforeTheFirstByteTheOldestTransferGetsTheRow() {
        var hold = TransferRowHold()
        let first = entry("a", transferredBytes: 0)
        let second = entry("b", transferredBytes: 0, startedAt: start + 0.01)

        hold.update(with: MTPTransferActivity(active: [first, second]), now: start)

        XCTAssertEqual(hold.rows.map(\.id), ["a"])
    }

    func testFilesQueuedBehindTheRowMakeItARunOfSeveral() {
        var hold = TransferRowHold()
        let moving = entry("a")
        let queued = entry("b", transferredBytes: 0, startedAt: start + 0.01)

        hold.update(with: MTPTransferActivity(active: [moving]), now: start)
        XCTAssertFalse(hold.isMultiFile)

        hold.update(with: MTPTransferActivity(active: [moving, queued]), now: start + 0.1)
        XCTAssertTrue(hold.isMultiFile)
    }

    /// The same copy seen the other way round, one file at a time. Both arrive
    /// at the panel as a single row, and both have to say so.
    func testFilesArrivingOneAfterTheNextAlsoMakeARunOfSeveral() {
        var hold = TransferRowHold()
        hold.update(with: MTPTransferActivity(active: [entry("a")]), now: start)
        let done = entry("a", state: .completed, transferredBytes: 100)

        hold.update(
            with: MTPTransferActivity(active: [entry("b")], recent: [done]),
            now: start + 0.1
        )

        XCTAssertTrue(hold.isMultiFile)
    }

    /// Latched for the length of the run: a copy drains to its last file, and a
    /// title dropping back to the singular there would rewrite itself mid-copy.
    func testARunStaysPluralOnceItsLastFileIsAlone() {
        var hold = TransferRowHold()
        let queued = entry("b", transferredBytes: 0, startedAt: start + 0.01)
        hold.update(with: MTPTransferActivity(active: [entry("a"), queued]), now: start)

        let done = entry("a", state: .completed, transferredBytes: 100)
        hold.update(
            with: MTPTransferActivity(active: [entry("b")], recent: [done]),
            now: start + 0.2
        )

        XCTAssertTrue(hold.isMultiFile)
    }

    func testThePluralIsForgottenOnceTheRunIsOver() {
        var hold = TransferRowHold()
        let queued = entry("b", transferredBytes: 0, startedAt: start + 0.01)
        hold.update(with: MTPTransferActivity(active: [entry("a"), queued]), now: start)
        XCTAssertTrue(hold.isMultiFile)

        hold.update(with: MTPTransferActivity(), now: start + TransferRowHold.holdInterval + 1)

        XCTAssertTrue(hold.rows.isEmpty)
        XCTAssertFalse(hold.isMultiFile)
    }

    /// The flicker itself: copying a folder of small files is a run of separate
    /// fetches, and between two of them the reports say nothing is active.
    func testTheGapBetweenTwoFilesDoesNotEmptyTheRows() {
        var hold = TransferRowHold()
        hold.update(with: MTPTransferActivity(active: [entry("a")]), now: start)

        let done = entry("a", state: .completed, transferredBytes: 100)
        hold.update(with: MTPTransferActivity(recent: [done]), now: start + 0.1)

        XCTAssertEqual(hold.rows.map(\.id), ["a"])
        // Drawn from the finished snapshot, so the bar reads full rather than
        // stopping wherever the last callback left it.
        XCTAssertEqual(hold.rows.first?.snapshot.transferredBytes, 100)
        XCTAssertEqual(hold.rows.first?.snapshot.state, .completed)
    }

    func testTheNextFileReplacesTheHeldRowAtOnce() {
        var hold = TransferRowHold()
        hold.update(with: MTPTransferActivity(active: [entry("a")]), now: start)
        let done = entry("a", state: .completed, transferredBytes: 100)
        hold.update(with: MTPTransferActivity(recent: [done]), now: start + 0.1)

        hold.update(
            with: MTPTransferActivity(active: [entry("b")], recent: [done]),
            now: start + 0.2
        )

        XCTAssertEqual(hold.rows.map(\.id), ["b"])
    }

    func testAHeldRowGoesAwayOnceTheHoldExpires() {
        var hold = TransferRowHold()
        hold.update(with: MTPTransferActivity(active: [entry("a")]), now: start)
        let done = entry("a", state: .completed, transferredBytes: 100)
        hold.update(with: MTPTransferActivity(recent: [done]), now: start + 0.1)

        let expired = start + TransferRowHold.holdInterval + 0.1
        XCTAssertTrue(hold.update(with: MTPTransferActivity(recent: [done]), now: expired))
        XCTAssertTrue(hold.rows.isEmpty)
    }

    /// Nothing to hold: a bar left standing where a cancelled transfer stopped
    /// would read as one still moving, and a failure has its own row.
    func testATransferThatDidNotCompleteIsNotHeld() {
        var hold = TransferRowHold()
        hold.update(with: MTPTransferActivity(active: [entry("a")]), now: start)

        let cancelled = entry("a", state: .cancelled)
        hold.update(with: MTPTransferActivity(recent: [cancelled]), now: start + 0.1)

        XCTAssertTrue(hold.rows.isEmpty)
    }

    func testUnchangedActivityDoesNotReportAChange() {
        var hold = TransferRowHold()
        let activity = MTPTransferActivity(active: [entry("a")])
        XCTAssertTrue(hold.update(with: activity, now: start))
        XCTAssertFalse(hold.update(with: activity, now: start + 0.1))
    }
}
