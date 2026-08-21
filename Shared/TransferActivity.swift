import Foundation
import notify

/// One file materialization, as the extension performing it last reported it.
///
/// Finder's copy sheet cannot show this. Copying out of a File Provider domain
/// happens in two phases: the system materializes the whole object, then copies
/// the now-local file. The sheet counts only the bytes it writes itself, and it
/// writes nothing until the last byte is off USB, so the entire download is
/// labelled "Preparing to copy" and no bar moves. The extension's `Progress` is
/// accurate the whole time; it simply has nowhere to be seen. This record is
/// what carries it out of the extension process to something that can show it.
struct MTPTransferSnapshot: Codable, Sendable, Identifiable, Equatable {
    /// Which way the bytes are moving. Both directions have the same problem —
    /// Finder shows no progress for either — but they are not the same event to
    /// a person watching, and the panel has to say which one it is.
    enum Direction: String, Codable, Sendable {
        case download
        case upload
    }

    enum State: String, Codable, Sendable {
        case active
        case completed
        case failed
        case cancelled
    }

    let id: String
    var itemName: String
    let direction: Direction
    /// Zero while the size is unknown, which distinguishes a transfer that has
    /// not reported its first byte from an empty file.
    var totalBytes: UInt64
    var transferredBytes: UInt64
    let startedAt: Date
    var updatedAt: Date
    var state: State
    var failureDetail: String?

    init(
        id: String,
        itemName: String,
        direction: Direction = .download,
        totalBytes: UInt64 = 0,
        transferredBytes: UInt64 = 0,
        startedAt: Date,
        updatedAt: Date? = nil,
        state: State = .active,
        failureDetail: String? = nil
    ) {
        self.id = id
        self.itemName = itemName
        self.direction = direction
        self.totalBytes = totalBytes
        self.transferredBytes = transferredBytes
        self.startedAt = startedAt
        self.updatedAt = updatedAt ?? startedAt
        self.state = state
        self.failureDetail = failureDetail
    }

    /// Decoded by hand for one reason: `direction` is newer than the report
    /// format, and a reader that meets a file written by an older extension
    /// still mid-transfer must not throw the whole report away over a missing
    /// key. Everything a download used to be is still a download.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        itemName = try container.decode(String.self, forKey: .itemName)
        direction = try container.decodeIfPresent(Direction.self, forKey: .direction) ?? .download
        totalBytes = try container.decode(UInt64.self, forKey: .totalBytes)
        transferredBytes = try container.decode(UInt64.self, forKey: .transferredBytes)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        state = try container.decode(State.self, forKey: .state)
        failureDetail = try container.decodeIfPresent(String.self, forKey: .failureDetail)
    }

    var isActive: Bool {
        state == .active
    }

    /// `nil` until the size is known, which is what tells the panel to draw an
    /// empty bar rather than one stuck at zero.
    var fractionCompleted: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(transferredBytes) / Double(totalBytes))
    }
}

/// Everything one domain's extension process is doing.
///
/// macOS runs a separate extension instance per domain, so each writes its own
/// file. Two phones copying at once therefore cannot overwrite each other's
/// report, and no cross-process merge is needed on either side.
struct MTPTransferReport: Codable, Sendable, Equatable {
    /// Finished transfers older than this are dropped, so the record of what a
    /// domain did cannot grow into a history.
    static let recentLifetime: TimeInterval = 300
    /// How many finished transfers one domain keeps.
    static let recentLimit = 5

    let domainIdentifier: String
    var deviceName: String
    var processIdentifier: Int32
    /// Refreshed on a timer while a transfer is active. A report whose
    /// heartbeat has stopped is how a reader identifies transfers abandoned by
    /// an extension the system killed mid-download; without it, a phone that
    /// was unplugged would leave a bar frozen at 40% forever.
    var heartbeat: Date
    var transfers: [MTPTransferSnapshot]

    init(
        domainIdentifier: String,
        deviceName: String,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        heartbeat: Date,
        transfers: [MTPTransferSnapshot] = []
    ) {
        self.domainIdentifier = domainIdentifier
        self.deviceName = deviceName
        self.processIdentifier = processIdentifier
        self.heartbeat = heartbeat
        self.transfers = transfers
    }

    var hasActiveTransfers: Bool {
        transfers.contains { $0.isActive }
    }

    /// Keeps every active transfer and only the newest handful of finished
    /// ones. Called after each state change rather than on a timer, because the
    /// file is rewritten then anyway.
    mutating func pruneFinishedTransfers(now: Date) {
        var kept: [MTPTransferSnapshot] = []
        var finished = 0
        for transfer in transfers.sorted(by: { $0.updatedAt > $1.updatedAt }) {
            if transfer.isActive {
                kept.append(transfer)
                continue
            }
            guard finished < Self.recentLimit,
                  now.timeIntervalSince(transfer.updatedAt) < Self.recentLifetime
            else { continue }
            finished += 1
            kept.append(transfer)
        }
        transfers = kept.sorted { $0.startedAt < $1.startedAt }
    }
}

/// The per-domain reports collapsed into one list, with transfers from
/// processes that are no longer reporting filtered out.
struct MTPTransferActivity: Sendable, Equatable {
    struct Entry: Identifiable, Sendable, Equatable {
        let snapshot: MTPTransferSnapshot
        let deviceName: String

        var id: String { snapshot.id }
    }

    /// How long a report may go without a heartbeat before its active
    /// transfers are treated as abandoned. Comfortably longer than the
    /// reporter's own interval, so an extension busy inside a blocking USB call
    /// is never mistaken for a dead one.
    static let heartbeatTimeout: TimeInterval = 10

    let active: [Entry]
    let recent: [Entry]

    init(active: [Entry] = [], recent: [Entry] = []) {
        self.active = active
        self.recent = recent
    }

    init(
        reports: [MTPTransferReport],
        now: Date,
        heartbeatTimeout: TimeInterval = MTPTransferActivity.heartbeatTimeout
    ) {
        var active: [Entry] = []
        var recent: [Entry] = []

        for report in reports {
            let isReporting = now.timeIntervalSince(report.heartbeat) < heartbeatTimeout
            for transfer in report.transfers {
                let entry = Entry(snapshot: transfer, deviceName: report.deviceName)
                if transfer.isActive {
                    // An abandoned transfer is dropped rather than shown as
                    // failed: nothing observed it fail, and a stuck bar is
                    // worse than a row that disappears.
                    if isReporting { active.append(entry) }
                } else if now.timeIntervalSince(transfer.updatedAt) < MTPTransferReport.recentLifetime {
                    recent.append(entry)
                }
            }
        }

        self.active = active.sorted { $0.snapshot.startedAt < $1.snapshot.startedAt }
        self.recent = recent
            .sorted { $0.snapshot.updatedAt > $1.snapshot.updatedAt }
            .prefix(MTPTransferReport.recentLimit)
            .map { $0 }
    }

    var isTransferring: Bool {
        !active.isEmpty
    }

    /// The one active transfer worth drawing.
    ///
    /// A copy of several files is not several transfers in flight. Finder asks
    /// the extension for each file separately and asks for several at once, but
    /// the USB path serializes them: one object is moving and the rest are
    /// sitting on the queue at zero bytes, waiting. Drawing a row each showed
    /// files that had not started, and the count swung up and down as the queue
    /// drained and refilled, taking the window's height with it.
    ///
    /// So the panel shows the one that is actually moving. Before the first
    /// byte of a copy nothing has moved yet, and the oldest is the one about to.
    var primary: Entry? {
        active.first { $0.snapshot.transferredBytes > 0 } ?? active.first
    }

    /// Downloads that failed, and only those. A cancelled transfer is somebody
    /// pressing ✕ or a phone being unplugged — they know, and reporting it back
    /// to them is noise.
    var failures: [Entry] {
        recent.filter { $0.snapshot.state == .failed }
    }

    var transferredBytes: UInt64 {
        measurable.reduce(0) { $0 + $1.snapshot.transferredBytes }
    }

    var totalBytes: UInt64 {
        measurable.reduce(0) { $0 + $1.snapshot.totalBytes }
    }

    /// Progress across every active transfer whose size is known. `nil` while no
    /// size is known yet.
    var fractionCompleted: Double? {
        let total = totalBytes
        guard total > 0 else { return nil }
        return min(1, Double(transferredBytes) / Double(total))
    }

    /// Transfers that can contribute to an aggregate. One whose size is still
    /// unknown would otherwise drag the total down as if it were empty.
    private var measurable: [Entry] {
        active.filter { $0.snapshot.totalBytes > 0 }
    }
}

/// Byte rate for an in-flight transfer, smoothed across reports.
///
/// MTP delivers in bursts and the reports are throttled, so an instantaneous
/// rate swings wide enough to make the panel unreadable. The exponential
/// average is only for display; nothing depends on its accuracy.
struct MTPTransferRateEstimator: Sendable {
    private struct Sample: Sendable {
        var bytes: UInt64
        var time: Date
        var bytesPerSecond: Double?
    }

    /// Weight given to the newest measurement. Low enough to ride out a stalled
    /// interval, high enough that the rate still tracks a phone slowing down.
    private let smoothing: Double
    private var samples: [String: Sample] = [:]

    init(smoothing: Double = 0.25) {
        self.smoothing = smoothing
    }

    /// Folds in one round of reports and forgets transfers that have ended.
    mutating func update(with activity: MTPTransferActivity) {
        var updated: [String: Sample] = [:]

        for entry in activity.active {
            let snapshot = entry.snapshot
            guard let previous = samples[snapshot.id] else {
                updated[snapshot.id] = Sample(
                    bytes: snapshot.transferredBytes,
                    time: snapshot.updatedAt,
                    bytesPerSecond: nil
                )
                continue
            }

            let elapsed = snapshot.updatedAt.timeIntervalSince(previous.time)
            // Reports repeat between updates; a sample of no elapsed time would
            // divide by zero, and one going backwards is a clock artifact.
            guard elapsed > 0.05, snapshot.transferredBytes >= previous.bytes else {
                updated[snapshot.id] = previous
                continue
            }

            let measured = Double(snapshot.transferredBytes - previous.bytes) / elapsed
            let smoothed = previous.bytesPerSecond.map {
                $0 + smoothing * (measured - $0)
            } ?? measured
            updated[snapshot.id] = Sample(
                bytes: snapshot.transferredBytes,
                time: snapshot.updatedAt,
                bytesPerSecond: smoothed
            )
        }

        samples = updated
    }

    func bytesPerSecond(for id: String) -> Double? {
        guard let rate = samples[id]?.bytesPerSecond, rate > 0 else { return nil }
        return rate
    }

    func estimatedTimeRemaining(for entry: MTPTransferActivity.Entry) -> TimeInterval? {
        let snapshot = entry.snapshot
        guard snapshot.totalBytes > snapshot.transferredBytes,
              let rate = bytesPerSecond(for: snapshot.id)
        else { return nil }
        return Double(snapshot.totalBytes - snapshot.transferredBytes) / rate
    }
}

/// Reads and writes transfer reports in the shared App Group container.
///
/// The extension and the containing app are separate sandboxed processes with
/// no direct connection, and the extension is launched by `fileproviderd` rather
/// than by the app. The App Group is the one channel both already have — it is
/// where the device registry lives too.
struct MTPTransferActivityStore: Sendable {
    private let directoryURL: URL
    /// Darwin notification posted after every write. Sandboxed processes may
    /// only use names within their App Group, hence the prefix. It is a
    /// latency optimization, not the mechanism: readers still poll, so a
    /// notification the system declines to deliver costs nothing.
    private let notificationName: String

    init(directoryURL: URL, notificationName: String) {
        self.directoryURL = directoryURL
        self.notificationName = notificationName
    }

    static func live(bundle: Bundle = .main) throws -> MTPTransferActivityStore {
        guard let identifier = bundle.object(forInfoDictionaryKey: "MTPAppGroup") as? String,
              !identifier.isEmpty
        else {
            throw MTPDeviceRegistryError.missingAppGroupIdentifier
        }
        guard let containerURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: identifier
        ) else {
            throw MTPDeviceRegistryError.unavailableAppGroupContainer(identifier)
        }
        return MTPTransferActivityStore(
            directoryURL: containerURL.appendingPathComponent("Transfers", isDirectory: true),
            notificationName: identifier + ".transfer-activity"
        )
    }

    func write(_ report: MTPTransferReport) throws {
        try FileManager.default.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(report).write(
            to: fileURL(forDomainIdentifier: report.domainIdentifier),
            options: .atomic
        )
    }

    func removeReport(forDomainIdentifier identifier: String) {
        try? FileManager.default.removeItem(at: fileURL(forDomainIdentifier: identifier))
    }

    /// Never throws: a half-written or foreign file in the directory must not
    /// take the panel down with it, and there is nothing useful to report.
    func loadReports() -> [MTPTransferReport] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil
        ) else { return [] }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(MTPTransferReport.self, from: data)
            }
    }

    func postChangeNotification() {
        notify_post(notificationName)
    }

    /// Calls `handler` on `queue` whenever any process posts a change. The
    /// returned token must be held; releasing it cancels the registration.
    func observeChanges(
        on queue: DispatchQueue,
        handler: @escaping @Sendable () -> Void
    ) -> MTPTransferActivityObservation? {
        var token: Int32 = 0
        let status = notify_register_dispatch(notificationName, &token, queue) { _ in
            handler()
        }
        guard status == UInt32(NOTIFY_STATUS_OK) else { return nil }
        return MTPTransferActivityObservation(token: token)
    }

    private func fileURL(forDomainIdentifier identifier: String) -> URL {
        directoryURL.appendingPathComponent(
            Self.fileName(forDomainIdentifier: identifier),
            isDirectory: false
        )
    }

    /// Domain identifiers are derived from a device's stable ID and contain no
    /// path separators today, but a file name is not the place to trust that.
    static func fileName(forDomainIdentifier identifier: String) -> String {
        let safe = String(identifier.map { character in
            character.isLetter || character.isNumber || character == "." || character == "-"
                ? character
                : "_"
        })
        return safe + ".json"
    }
}

/// Keeps a Darwin notification registration alive and cancels it on release.
final class MTPTransferActivityObservation: @unchecked Sendable {
    private let token: Int32

    init(token: Int32) {
        self.token = token
    }

    deinit {
        notify_cancel(token)
    }
}
