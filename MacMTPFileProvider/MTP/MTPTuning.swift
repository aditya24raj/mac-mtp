import Foundation

/// Every number that decides how this provider behaves, on one screen.
///
/// These are findings, not preferences. Each was measured against a real phone,
/// and several record the simpler thing being tried first and losing. Before
/// changing one, read what it cost to arrive at — `Docs/Measurements.md`, linked
/// per value below.
enum MTPTuning {
    // MARK: - Reading a folder

    /// Smallest folder read with one bulk property query instead of a metadata
    /// request per child. Below it the bulk read's fixed cost is not worth
    /// paying. [why](../../Docs/Measurements.md#bulk-folder-threshold)
    static let bulkFolderThreshold = 8

    /// Folder size above which a bulk result may be a few objects short and
    /// still be trusted; below it, re-reading per object is cheap enough that
    /// nothing has to be assumed.
    /// [why](../../Docs/Measurements.md#bulk-missing-tolerance)
    static let bulkMissingToleranceFloor = 100

    /// How many folders in a row may fail to produce a bulk result before the
    /// device is taken to be one that cannot answer the query at all.
    static let bulkRejectionsBeforeDisabling = 3

    /// How long a folder read stays good enough to answer a fresh enumeration
    /// without owing the device a re-read. Sets how out of date a folder may
    /// get, not how often opening one blocks.
    /// [why](../../Docs/Measurements.md#listing-freshness-window)
    static let listingFreshnessWindow: TimeInterval = 60

    // MARK: - Handing a folder to Finder

    /// Items a large folder's first pass reports before claiming to have
    /// finished. Bought entirely in blank window; return to 25 if opening a
    /// large folder reads as a flash of rows then a wait.
    /// [why](../../Docs/Measurements.md#first-chunk-size)
    static let firstChunkSize = 100

    /// Largest folder still reported whole by its first pass, never touching
    /// the change feed. Deliberately not lowered alongside `firstChunkSize`.
    /// [why](../../Docs/Measurements.md#complete-folder-limit)
    static let completeFolderLimit = 100

    /// Items per working-set change batch.
    /// [why](../../Docs/Measurements.md#change-batch-size)
    static let changeBatchSize = 100

    // MARK: - Changes the device makes itself

    /// How often the device's own events are collected. Pure detection
    /// latency: the poll submits no USB traffic.
    /// [why](../../Docs/Measurements.md#event-poll-interval)
    static let eventPollInterval: TimeInterval = 0.25

    /// How long to wait before re-reading a folder whose device-driven re-read
    /// found nothing. A new object is not enumerable the instant the device
    /// announces it. [why](../../Docs/Measurements.md#event-retry-delay)
    static let eventRetryDelay: TimeInterval = 3

    /// Most additions attributed to folders one at a time before the batch is
    /// treated as too large to itemise and every cached folder is re-read.
    /// [why](../../Docs/Measurements.md#maximum-attributed-additions)
    static let maximumAttributedAdditions = 32

    /// How far up a parent chain to walk before giving up. A storage root is
    /// two or three levels above anything a camera writes; a longer chain means
    /// the device is answering in a way this cannot make sense of.
    static let maximumParentWalk = 12

    /// One health line a minute at the poll rate above.
    static let pollsPerHealthReport = 240

    /// Events held before the individual handles stop being worth keeping.
    /// Past this every cached folder is re-read anyway, which is what a burst
    /// of this size means: someone is copying thousands of files onto the phone
    /// from somewhere else.
    static let eventQueueLimit = 512

    // MARK: - Previews

    /// Misses in a row before a device is taken not to implement previews at
    /// all — and the far higher bar that applies while it may simply be busy
    /// waking up. [why](../../Docs/Measurements.md#thumbnail-first-contact)
    static let thumbnailMissesBeforeBackingOff = 8
    static let thumbnailMissesBeforeBackingOffDuringFirstContact = 60

    /// How long after the first request a device is still given the benefit of
    /// the doubt, and how long a back-off lasts once one is taken.
    static let thumbnailFirstContact: TimeInterval = 30
    static let thumbnailBackOff: TimeInterval = 60

    /// Items remembered as having no preview, so Finder scrolling past them
    /// again costs no round trip.
    static let thumbnailMissesRemembered = 4_000

    // MARK: - What survives a relaunch

    /// Items held in the durable metadata snapshot. The whole file is decoded
    /// in the extension's initializer, before anything can be answered, so this
    /// is the largest fixed cost in a cold open.
    /// [why](../../Docs/Measurements.md#metadata-snapshot-shape)
    static let metadataSnapshotItems = 20_000
}
