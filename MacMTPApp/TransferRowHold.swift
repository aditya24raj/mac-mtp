import Foundation

/// Keeps the transfers panel's rows still while a copy runs.
///
/// Copying a folder of small files is not one transfer. It is a run of very
/// short ones with gaps between them: each file is begun, finished, and gone
/// from the reports before the next one begins. Passed straight through, the
/// panel empties to "No transfers in progress" and springs back several times a
/// second, and the window resizes with it — which is what a run of small items
/// looks like from the outside.
///
/// So a row that has just finished stays up for a moment, but only while
/// nothing has replaced it: the instant another transfer is active, that is
/// what the panel shows. A held row is redrawn from the finished snapshot
/// rather than the last active one, so it reads as a completed bar rather than
/// one frozen at 96%.
///
/// It is also what makes a run a run. The panel draws a single row whichever
/// way a copy of several files arrives at it — queued up together or one after
/// the next — and needs to know it is showing one of many so it can say so.
/// That question can only be answered across the gaps, which is here.
struct TransferRowHold {
    /// Long enough to bridge the gap between two files of a run, which for
    /// small ones is well under a tenth of a second. Deliberately the interval
    /// the panel waits before closing, so the last row of a copy goes away with
    /// the window rather than after it.
    static let holdInterval: TimeInterval = TransferWindowAutomation.closeDelay

    private(set) var rows: [MTPTransferActivity.Entry] = []
    /// Whether the run on screen has covered more than one file. Latched for
    /// the length of the run rather than read off the moment: a copy drains to
    /// its last file, and a title that dropped back to the singular there would
    /// rewrite itself mid-copy for no reason a person could see.
    private(set) var isMultiFile = false
    private var expiry: Date?
    /// Every file this run has shown or queued. Only its size matters; the ids
    /// are kept because a file that appears, finishes, and reappears in the
    /// reports must not count twice.
    private var runIdentifiers: Set<String> = []

    /// Folds in one round of activity. Returns whether anything the panel
    /// draws changed, so a caller can avoid republishing what nobody would see
    /// move.
    @discardableResult
    mutating func update(with activity: MTPTransferActivity, now: Date) -> Bool {
        let updated: [MTPTransferActivity.Entry]

        if let primary = activity.primary {
            expiry = nil
            // Every active transfer counts towards the run, not just the one
            // being drawn: the others are the same copy, queued behind it.
            runIdentifiers.formUnion(activity.active.map(\.id))
            updated = [primary]
        } else if let expiry {
            updated = now < expiry ? finished(rows, in: activity) : []
        } else if !rows.isEmpty {
            let held = finished(rows, in: activity)
            expiry = held.isEmpty ? nil : now.addingTimeInterval(Self.holdInterval)
            updated = held
        } else {
            updated = []
        }

        if updated.isEmpty {
            expiry = nil
            runIdentifiers.removeAll()
        }

        let isMultiFile = runIdentifiers.count > 1
        guard updated != rows || isMultiFile != self.isMultiFile else { return false }
        rows = updated
        self.isMultiFile = isMultiFile
        return true
    }

    /// The finished snapshot of each held row, dropping any that did not
    /// complete. A cancelled or failed transfer is not held: holding one would
    /// leave a bar standing where it stopped as if it were still moving, and a
    /// failure has its own row that says what happened.
    private func finished(
        _ held: [MTPTransferActivity.Entry],
        in activity: MTPTransferActivity
    ) -> [MTPTransferActivity.Entry] {
        let completed = Dictionary(
            activity.recent.filter { $0.snapshot.state == .completed }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return held.compactMap { completed[$0.id] }
    }
}
