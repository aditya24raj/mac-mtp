import Foundation
import OSLog

/// Watches the shared App Group for transfer reports and keeps the Transfers
/// panel in step with them.
///
/// Two things wake it. Every write posts a Darwin notification, which is what
/// makes the bar feel immediate; a timer reads anyway, which is what makes it
/// correct. The timer is not a fallback for a missed notification alone — a
/// report also goes stale purely by the passage of time, when the extension
/// behind an in-flight transfer stops reporting, and only a clock can notice
/// that.
@MainActor
final class TransferActivityMonitor: ObservableObject {
    /// Slow enough to be invisible on an idle Mac — this timer costs less than
    /// the USB reconcile scan that runs alongside it.
    static let idleInterval: TimeInterval = 2
    /// Fast enough that a rate and a countdown both look live between the
    /// reporter's own updates.
    static let activeInterval: TimeInterval = 0.25

    @Published private(set) var activity = MTPTransferActivity()
    /// What the panel draws: at most one row — the transfer actually moving
    /// bytes — held still across the gaps between the files of one copy.
    /// Separate from `activity`, which stays a faithful reading of the reports.
    @Published private(set) var rows: [MTPTransferActivity.Entry] = []
    /// Whether that row is one file out of several. The panel says so in its
    /// title, which is the only place a copy of a folder is distinguishable
    /// from a copy of one file now that both draw a single row.
    @Published private(set) var isMultiFileRun = false
    /// Failures that have not been seen yet. Separate from `activity` because a
    /// failure lingers in the reports for minutes, and a panel that reopened
    /// for one every time a later copy started would be worse than useless.
    @Published private(set) var unseenFailures: [MTPTransferActivity.Entry] = []

    private let store: MTPTransferActivityStore?
    private let log = Logger(subsystem: "dev.macmtp.prototype", category: "transfers")
    private let readQueue = DispatchQueue(label: "mac-mtp.transfer-monitor", qos: .utility)
    private var estimator = MTPTransferRateEstimator()
    private var hold = TransferRowHold()
    private var observation: MTPTransferActivityObservation?
    private var timer: Timer?
    private var isReading = false
    private var hasStarted = false
    private var seenFailures: Set<String> = []

    init(store: MTPTransferActivityStore? = nil) {
        if let store {
            self.store = store
            return
        }
        do {
            self.store = try MTPTransferActivityStore.live()
        } catch {
            self.store = nil
            log.error(
                "Transfer progress is unavailable: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func start() {
        guard !hasStarted, let store else { return }
        hasStarted = true

        observation = store.observeChanges(on: readQueue) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        scheduleTimer(interval: Self.idleInterval)
        refresh()
    }

    func stop() {
        hasStarted = false
        observation = nil
        timer?.invalidate()
        timer = nil
    }

    /// Called when the panel showing them goes away: closing it is how someone
    /// says they have read them.
    func markFailuresSeen() {
        seenFailures.formUnion(activity.failures.map(\.id))
        if !unseenFailures.isEmpty {
            unseenFailures = []
        }
    }

    func bytesPerSecond(for entry: MTPTransferActivity.Entry) -> Double? {
        estimator.bytesPerSecond(for: entry.id)
    }

    func timeRemaining(for entry: MTPTransferActivity.Entry) -> TimeInterval? {
        estimator.estimatedTimeRemaining(for: entry)
    }

    private func refresh() {
        guard let store, !isReading else { return }
        isReading = true
        readQueue.async { [weak self] in
            let reports = store.loadReports()
            Task { @MainActor in self?.apply(reports) }
        }
    }

    private func apply(_ reports: [MTPTransferReport]) {
        isReading = false
        let wasShowingRows = !rows.isEmpty
        let now = Date()
        let activity = MTPTransferActivity(reports: reports, now: now)
        estimator.update(with: activity)
        // The idle poll reads the same unchanged reports every two seconds.
        // Publishing them anyway would redraw the status item forever.
        if activity != self.activity {
            self.activity = activity
        }
        if hold.update(with: activity, now: now) {
            if rows != hold.rows {
                rows = hold.rows
            }
            if isMultiFileRun != hold.isMultiFile {
                isMultiFileRun = hold.isMultiFile
            }
        }

        // Forget acknowledgements for failures the reports have aged out, so
        // the set cannot grow for the life of the process.
        let known = Set(activity.failures.map(\.id))
        seenFailures.formIntersection(known)
        let unseen = activity.failures.filter { !seenFailures.contains($0.id) }
        if unseen.map(\.id) != unseenFailures.map(\.id) {
            unseenFailures = unseen
        }

        // Keyed on the rows rather than on `isTransferring`, for two reasons.
        // The fast timer is what expires a held row, and it also stops the
        // interval from being torn down and rebuilt once per file across a run
        // of small ones.
        let isShowingRows = !rows.isEmpty
        if isShowingRows != wasShowingRows {
            scheduleTimer(interval: isShowingRows ? Self.activeInterval : Self.idleInterval)
        }
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // The default mode alone stops the countdown while a menu is tracking,
        // which is exactly when someone is looking at it.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }
}
