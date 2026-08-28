import FileProvider
import Foundation
import UniformTypeIdentifiers

final class FileProviderItem: NSObject, NSFileProviderItem, @unchecked Sendable {
    private let model: MTPItem?
    private let rootDisplayName: String

    init(rootDisplayName: String) {
        model = nil
        self.rootDisplayName = rootDisplayName
        super.init()
    }

    init(model: MTPItem) {
        self.model = model
        // Non-root items never use this value. Keep the adapter independent
        // from whichever device name owns the current File Provider domain.
        rootDisplayName = ""
        super.init()
    }

    var itemIdentifier: NSFileProviderItemIdentifier {
        guard let model else {
            return .rootContainer
        }
        return NSFileProviderItemIdentifier(model.id.fileProviderIdentifier)
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        guard let model, let parentID = model.parentID else {
            return .rootContainer
        }
        return NSFileProviderItemIdentifier(parentID.fileProviderIdentifier)
    }

    var filename: String {
        model?.name ?? rootDisplayName
    }

    var capabilities: NSFileProviderItemCapabilities {
        // FileProvider spends two bits here and reads each of them two ways:
        // `allowsContentEnumerating` is `allowsReading`, and
        // `allowsAddingSubItems` is `allowsWriting`. Each case below names the
        // reading that applies to its kind, which is why a file and a folder
        // can look like they differ where the bits do not.
        guard let model else {
            // The domain root holds storages, and a storage is not an object
            // anyone can create, delete, or rename. Nothing may be written
            // here — only inside a storage.
            return [.allowsReading]
        }

        switch model.kind {
        case .storage:
            // A storage can be written into but not itself changed: MTP has no
            // operation that renames, moves, or deletes one.
            return [.allowsReading, .allowsAddingSubItems]
        case .folder:
            return [
                .allowsReading,
                .allowsAddingSubItems,
                .allowsRenaming,
                .allowsReparenting,
                .allowsDeleting,
            ]
        case .file:
            return [
                .allowsReading,
                .allowsWriting,
                .allowsRenaming,
                .allowsReparenting,
                .allowsDeleting,
            ]
        }
    }

    var itemVersion: NSFileProviderItemVersion {
        let identifier = itemIdentifier.rawValue
        let size = model?.size ?? 0
        let modified = model?.modificationDate?.timeIntervalSince1970 ?? 0
        return NSFileProviderItemVersion(
            contentVersion: Data("content-v1:\(identifier):\(size):\(modified)".utf8),
            metadataVersion: Data("metadata-v1:\(identifier):\(size):\(modified)".utf8)
        )
    }

    var contentType: UTType {
        guard let model else {
            return .folder
        }

        switch model.kind {
        case .storage, .folder:
            return .folder
        case .file:
            let fileExtension = (model.name as NSString).pathExtension.lowercased()
            return UTType(filenameExtension: fileExtension) ?? .data
        }
    }

    var documentSize: NSNumber? {
        model?.size.map(NSNumber.init(value:))
    }

    /// Stands in for a creation date nothing here knows.
    ///
    /// MTP carries one, but reading it costs a folder-scoped transaction per
    /// property and the bulk listing path deliberately does not ask — see the
    /// note on DateModified in `LibMTPBackend.bulkChildren`. A fixed date is
    /// used rather than `nil` so the value is the same on every enumeration of
    /// the same item: it also backs `contentModificationDate` for an item read
    /// through that path, and a value that moved would make Finder treat
    /// unchanged items as modified. 2025-01-01 UTC, chosen only for being
    /// obviously not a real timestamp.
    private static let placeholderDate = Date(timeIntervalSince1970: 1_735_689_600)

    var creationDate: Date? {
        Self.placeholderDate
    }

    var contentModificationDate: Date? {
        model?.modificationDate ?? creationDate
    }

    var isUploaded: Bool {
        true
    }
}
