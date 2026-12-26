import Foundation

/// Measured read-only backend tuning. See Docs/Measurements.md for provenance.
enum MTPTuning {
    static let bulkFolderThreshold = 8
    static let bulkMissingToleranceFloor = 100
    static let bulkRejectionsBeforeDisabling = 3
    static let listingFreshnessWindow: TimeInterval = 60
    static let handleTrustWindow: Duration = .seconds(1)
    static let folderOperationsPerWaitingRead = 8
    static let metadataSnapshotItems = 20_000
}

