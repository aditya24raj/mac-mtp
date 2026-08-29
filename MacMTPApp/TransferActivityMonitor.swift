import FileProvider
import Foundation

/// Reads transfer reports from the system-brokered File Provider service and
/// keeps the Transfers panel in step with them.
///
/// Production polls the service because a report also changes purely with the
/// passage of time; injected file-store tests retain the old notification wake
/// as a fast path.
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
    @Published private(set) var row: MTPTransferActivity.Entry?
    /// Whether that row is one file out of several. The panel says so in its
    /// title, which is the only place a copy of a folder is distinguishable
    /// from a copy of one file now that both draw a single row.
    @Published private(set) var isMultiFileRun = false
    /// Failures that have not been seen yet. Separate from `activity` because a
    /// failure lingers in the reports for minutes, and a panel that reopened
    /// for one every time a later copy started would be worse than useless.
    @Published private(set) var unseenFailures: [MTPTransferActivity.Entry] = []

    private let store: MTPTransferActivityStore?
    private let readQueue = DispatchQueue(label: "dev.mac-mtp.transfer-monitor", qos: .utility)
    private var estimator = MTPTransferRateEstimator()
    private var hold = TransferRowHold()
    private var observation: MTPTransferActivityObservation?
    private var timer: Timer?
    private var isReading = false
    private var hasStarted = false
    private var seenFailures: Set<String> = []
    private var serviceReadTask: Task<Void, Never>?

    init(store: MTPTransferActivityStore? = nil) {
        self.store = store
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        if let store {
            observation = store.observeChanges(on: readQueue) { [weak self] in
                Task { @MainActor in self?.refresh() }
            }
        }
        scheduleTimer(interval: Self.idleInterval)
        refresh()
    }

    func stop() {
        hasStarted = false
        observation = nil
        serviceReadTask?.cancel()
        serviceReadTask = nil
        isReading = false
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
        guard !isReading else { return }
        isReading = true
        if let store {
            readQueue.async { [weak self] in
                let reports = store.loadReports()
                Task { @MainActor in self?.apply(reports) }
            }
            return
        }

        serviceReadTask = Task { [weak self] in
            let reports = await Self.loadProviderReports()
            guard !Task.isCancelled else { return }
            self?.apply(reports)
        }
    }

    private nonisolated static func loadProviderReports() async -> [MTPTransferReport] {
        guard let domains = try? await NSFileProviderManager.domains() else { return [] }
        var reports: [MTPTransferReport] = []
        for domain in domains where MTPDeviceDescriptor.matches(
            domainIdentifierRawValue: domain.identifier.rawValue
        ) {
            if let report = await loadProviderReport(from: domain) {
                reports.append(report)
            }
        }
        return reports
    }

    private nonisolated static func loadProviderReport(
        from domain: NSFileProviderDomain
    ) async -> MTPTransferReport? {
        guard let manager = NSFileProviderManager(for: domain),
              let service = try? await manager.service(
                named: MTPTransferReportService.name,
                for: .rootContainer
              ),
              let sendableConnection = await serviceConnection(for: service)
        else { return nil }
        let connection = sendableConnection.value

        connection.remoteObjectInterface = NSXPCInterface(
            with: MTPTransferReportServiceProtocol.self
        )
        connection.resume()
        defer { connection.invalidate() }

        let data: Data? = await withCheckedContinuation { continuation in
            let reply = OneShotContinuation(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                reply.resume(returning: nil)
            } as? MTPTransferReportServiceProtocol
            guard let proxy else {
                reply.resume(returning: nil)
                return
            }
            proxy.fetchTransferReport { reply.resume(returning: $0) }
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(MTPTransferReport.self, from: data)
    }

    private nonisolated static func serviceConnection(
        for service: NSFileProviderService
    ) async -> SendableXPCConnection? {
        await withCheckedContinuation { continuation in
            let reply = OneShotContinuation(continuation)
            service.getFileProviderConnection { connection, _ in
                reply.resume(
                    returning: connection.map(SendableXPCConnection.init)
                )
            }
        }
    }

    private func apply(_ reports: [MTPTransferReport]) {
        isReading = false
        let wasShowingRow = row != nil
        let now = Date()
        let activity = MTPTransferActivity(reports: reports, now: now)
        estimator.update(with: activity)
        // The idle poll reads the same unchanged reports every two seconds.
        // Publishing them anyway would redraw the status item forever.
        if activity != self.activity {
            self.activity = activity
        }
        if hold.update(with: activity, now: now) {
            if row != hold.row {
                row = hold.row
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

        // Keyed on the row rather than on `isTransferring`, for two reasons.
        // The fast timer is what expires a held row, and it also stops the
        // interval from being torn down and rebuilt once per file across a run
        // of small ones.
        let isShowingRow = row != nil
        if isShowingRow != wasShowingRow {
            scheduleTimer(interval: isShowingRow ? Self.activeInterval : Self.idleInterval)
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

private final class SendableXPCConnection: @unchecked Sendable {
    let value: NSXPCConnection

    init(_ value: NSXPCConnection) {
        self.value = value
    }
}

private final class OneShotContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: sending Value) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(returning: value)
    }
}
