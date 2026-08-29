import FileProvider
import Foundation

/// Publishes this domain's in-flight transfers to the File Provider service
/// endpoint so the containing app's Transfers panel can show what Finder's
/// copy sheet cannot.
///
/// Uploads have the same problem as downloads and are reported the same way.
/// Finder is if anything blinder in that direction: it finishes writing the
/// file into the domain in a moment and considers the copy done, while the
/// object has not started moving over USB yet.
///
/// This runs on the libmtp progress callback, which fires around 1700 times a
/// second inside the blocking C transfer call, so reports are throttled to a
/// rate a person can read. The optional persistence sink used by tests stays on
/// a private queue so nothing on the USB path waits on the filesystem.
final class TransferReporter: @unchecked Sendable {
    /// Fast enough to look live, slow enough that a 20-second download costs
    /// about 130 small writes rather than 34,000.
    static let defaultFlushInterval: TimeInterval = 0.15
    /// Keeps a transfer visible while it is stalled — a locked phone can take
    /// several seconds to produce its first byte, and no callback arrives until
    /// it does. Well inside `MTPTransferActivity.heartbeatTimeout`.
    static let defaultHeartbeatInterval: TimeInterval = 2

    /// Retained as an injected test sink. Production reads the in-memory report
    /// through `NSFileProviderServiceSource`, without shared-container I/O.
    private let store: MTPTransferActivityStore?
    private let flushInterval: TimeInterval
    private let heartbeatInterval: TimeInterval?
    private let now: @Sendable () -> Date
    private let queue = DispatchQueue(label: "dev.mac-mtp.transfer-reporter", qos: .utility)
    private let lock = NSLock()
    private var report: MTPTransferReport
    private var lastFlush = Date.distantPast
    private var heartbeatTimer: DispatchSourceTimer?

    init(
        store: MTPTransferActivityStore? = nil,
        domainIdentifier: String,
        deviceName: String,
        flushInterval: TimeInterval = TransferReporter.defaultFlushInterval,
        heartbeatInterval: TimeInterval? = TransferReporter.defaultHeartbeatInterval,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.store = store
        self.flushInterval = flushInterval
        self.heartbeatInterval = heartbeatInterval
        self.now = now
        report = MTPTransferReport(
            domainIdentifier: domainIdentifier,
            deviceName: deviceName,
            heartbeat: now()
        )
    }

    /// Records a transfer that is starting and returns the identifier its later
    /// updates carry. Written immediately: the gap before the first byte is the
    /// part of a transfer that most needs something on screen.
    @discardableResult
    func begin(
        itemName: String,
        direction: MTPTransferSnapshot.Direction = .download,
        totalBytes: UInt64,
        id: String = UUID().uuidString
    ) -> String {
        let timestamp = now()
        lock.withLock {
            report.transfers.append(
                MTPTransferSnapshot(
                    id: id,
                    itemName: itemName,
                    direction: direction,
                    totalBytes: totalBytes,
                    startedAt: timestamp
                )
            )
            report.pruneFinishedTransfers(now: timestamp)
        }
        startHeartbeat()
        flush(force: true)
        return id
    }

    /// Folds in one progress callback. Cheap enough to call from the transfer
    /// thread on every byte range libmtp reports.
    func update(_ id: String, transferredBytes: UInt64, totalBytes: UInt64) {
        let timestamp = now()
        lock.withLock {
            guard let index = report.transfers.firstIndex(where: { $0.id == id }),
                  report.transfers[index].isActive
            else { return }

            // libmtp reports the object size plus 16 bytes of PTP bulk header,
            // so the size from metadata wins whenever there is one.
            if report.transfers[index].totalBytes == 0 {
                report.transfers[index].totalBytes = totalBytes
            }
            let known = report.transfers[index].totalBytes
            report.transfers[index].transferredBytes = known > 0
                ? min(transferredBytes, known)
                : transferredBytes
            report.transfers[index].updatedAt = timestamp
        }
        flush(force: false)
    }

    func finish(
        _ id: String,
        state: MTPTransferSnapshot.State,
        detail: String? = nil
    ) {
        let timestamp = now()
        lock.withLock {
            guard let index = report.transfers.firstIndex(where: { $0.id == id }) else { return }
            report.transfers[index].state = state
            report.transfers[index].updatedAt = timestamp
            report.transfers[index].failureDetail = detail
            if state == .completed, report.transfers[index].totalBytes > 0 {
                // The last callback lands before the final block is written, so
                // a completed transfer that stops at 99% would otherwise stay
                // there in the recent list.
                report.transfers[index].transferredBytes = report.transfers[index].totalBytes
            }
            report.pruneFinishedTransfers(now: timestamp)
        }
        flush(force: true)
        stopHeartbeatWhenIdle()
    }

    /// The extension is going away, and every transfer in flight dies with it.
    /// Recording that is better than leaving a reader to age the transfer out,
    /// which it can only do after a timeout of visibly stuck progress.
    func invalidate() {
        let timestamp = now()
        let hadTransfers = lock.withLock {
            for index in report.transfers.indices where report.transfers[index].isActive {
                report.transfers[index].state = .cancelled
                report.transfers[index].updatedAt = timestamp
            }
            report.pruneFinishedTransfers(now: timestamp)
            return !report.transfers.isEmpty
        }
        if hadTransfers {
            flush(force: true)
        }
        stopHeartbeatWhenIdle()
    }

    /// Blocks until every queued write has landed. Tests only.
    func waitForPendingWrites() {
        queue.sync {}
    }

    func encodedReport() -> Data? {
        let snapshot = lock.withLock { report }
        return try? JSONEncoder().encode(snapshot)
    }

    private func flush(force: Bool) {
        let pending: MTPTransferReport? = lock.withLock {
            let timestamp = now()
            guard force || timestamp.timeIntervalSince(lastFlush) >= flushInterval else {
                return nil
            }
            lastFlush = timestamp
            report.heartbeat = timestamp
            return report
        }
        guard let pending else { return }

        guard let store = self.store else { return }
        queue.async {
            do {
                try store.write(pending)
                store.postChangeNotification()
            } catch {
                ProviderLog.fetch.error(
                    "Could not publish transfer progress: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    private func startHeartbeat() {
        guard let heartbeatInterval else { return }
        let timer: DispatchSourceTimer? = lock.withLock {
            guard heartbeatTimer == nil else { return nil }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            heartbeatTimer = timer
            return timer
        }
        guard let timer else { return }

        timer.schedule(deadline: .now() + heartbeatInterval, repeating: heartbeatInterval)
        timer.setEventHandler { [weak self] in
            self?.flush(force: true)
        }
        timer.resume()
    }

    private func stopHeartbeatWhenIdle() {
        let timer: DispatchSourceTimer? = lock.withLock {
            guard !report.hasActiveTransfers else { return nil }
            let timer = heartbeatTimer
            heartbeatTimer = nil
            return timer
        }
        timer?.cancel()
    }
}

private final class MTPTransferReportServiceObject: NSObject,
    MTPTransferReportServiceProtocol
{
    private let reporter: TransferReporter

    init(reporter: TransferReporter) {
        self.reporter = reporter
    }

    func fetchTransferReport(reply: @escaping (Data?) -> Void) {
        reply(reporter.encodedReport())
    }
}

final class MTPTransferReportServiceSource: NSObject, NSFileProviderServiceSource,
    NSXPCListenerDelegate
{
    let serviceName: NSFileProviderServiceName = MTPTransferReportService.name
    let isRestricted = true

    private let listener = NSXPCListener.anonymous()
    private let serviceObject: MTPTransferReportServiceObject

    init(reporter: TransferReporter) {
        serviceObject = MTPTransferReportServiceObject(reporter: reporter)
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint {
        listener.endpoint
    }

    func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection connection: NSXPCConnection
    ) -> Bool {
        connection.exportedInterface = NSXPCInterface(
            with: MTPTransferReportServiceProtocol.self
        )
        connection.exportedObject = serviceObject
        connection.resume()
        return true
    }
}
