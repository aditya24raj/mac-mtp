import Foundation

/// Decides which items are worth asking the device for a preview, and when a
/// device has shown it cannot answer at all.
///
/// Every question costs a USB round trip on the one queue that also carries
/// folder listings and downloads, so the job here is to spend those round trips
/// only where a preview can plausibly come back — and, just as importantly, to
/// keep items that were never going to have one from being read as evidence
/// against the device.
final class MTPThumbnailPolicy: @unchecked Sendable {
    enum Decision: Equatable {
        /// Worth a round trip.
        case ask
        /// Nothing to gain: the item cannot have a preview, this one is already
        /// known not to, or the device is currently backed off.
        case skip
    }

    /// Formats a phone's responder is expected to have a preview for.
    ///
    /// This does not decide what gets asked — an unlisted format is still tried
    /// once, because guessing wrong here would silently cost real thumbnails.
    /// It decides only which misses count as evidence that the device is
    /// broken, which is why an incomplete list is safe.
    private static let previewableExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2",
        "mp4", "mov", "m4v", "3gp", "avi", "mkv", "webm", "mpg", "mpeg",
    ]

    private let failuresBeforeBackingOff: Int
    private let backOffInterval: TimeInterval
    private let maximumRememberedMisses: Int
    private let now: @Sendable () -> Date

    private let lock = NSLock()
    private var consecutiveMisses = 0
    private var backedOffUntil: Date?
    /// Whether this device has ever answered with a preview.
    ///
    /// Backing off asks whether the responder implements `GetThumb`, and one
    /// preview settles that for the session. Without this, a phone that was
    /// locked or whose session was contended returned a run of misses that
    /// read as "cannot do thumbnails" — observed on a Pixel 6a that had been
    /// serving them ten at a time — and every icon in view went generic for a
    /// minute. Finder caches those answers, so they stayed generic afterwards.
    private var hasProvidedPreview = false
    private var itemsWithoutPreview: Set<MTPItemID> = []
    private var missOrder: [MTPItemID] = []

    init(
        failuresBeforeBackingOff: Int = 8,
        backOffInterval: TimeInterval = 60,
        maximumRememberedMisses: Int = 4_000,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.failuresBeforeBackingOff = failuresBeforeBackingOff
        self.backOffInterval = backOffInterval
        self.maximumRememberedMisses = max(1, maximumRememberedMisses)
        self.now = now
    }

    func decision(for item: MTPItem) -> Decision {
        // Folders and storages have no embedded preview on any responder, and
        // Finder asks for them by the dozen while browsing.
        guard item.kind == .file else { return .skip }

        return lock.withLock {
            guard !itemsWithoutPreview.contains(item.id) else { return .skip }
            return isEnabledLocked() ? .ask : .skip
        }
    }

    func recordPreview() {
        lock.withLock {
            consecutiveMisses = 0
            hasProvidedPreview = true
        }
    }

    /// Records that the device returned no preview for an item that was asked.
    /// Returns `true` the one time this backs the device off.
    func recordMiss(for item: MTPItem) -> Bool {
        lock.withLock {
            // A format that carries no preview will not grow one during this
            // session. Remember it instead of paying the round trip again every
            // time Finder scrolls past it.
            guard Self.expectsPreview(for: item) else {
                rememberMissLocked(item.id)
                return false
            }

            // A device that has answered once can answer. After that a run of
            // misses means the phone is busy, locked, or holding objects this
            // build asked for badly — none of which is fixed by refusing to
            // ask, and all of which pass.
            guard !hasProvidedPreview else { return false }

            // Only a miss on something that should have had a preview says
            // anything about the responder. Counting the rest is what let one
            // folder of PDFs disable previews for the whole device.
            consecutiveMisses += 1
            guard backedOffUntil == nil, consecutiveMisses >= failuresBeforeBackingOff else {
                return false
            }
            backedOffUntil = now().addingTimeInterval(backOffInterval)
            return true
        }
    }

    /// Backing off is deliberately temporary. A phone that has just woken, or a
    /// run of objects that genuinely have no preview, must not cost thumbnails
    /// for the rest of the session.
    private func isEnabledLocked() -> Bool {
        guard let backedOffUntil else { return true }
        guard now() >= backedOffUntil else { return false }
        self.backedOffUntil = nil
        consecutiveMisses = 0
        return true
    }

    private func rememberMissLocked(_ id: MTPItemID) {
        guard itemsWithoutPreview.insert(id).inserted else { return }
        missOrder.append(id)

        guard missOrder.count > maximumRememberedMisses else { return }
        let excess = missOrder.count - maximumRememberedMisses
        for evicted in missOrder.prefix(excess) {
            itemsWithoutPreview.remove(evicted)
        }
        missOrder.removeFirst(excess)
    }

    private static func expectsPreview(for item: MTPItem) -> Bool {
        previewableExtensions.contains((item.name as NSString).pathExtension.lowercased())
    }
}
