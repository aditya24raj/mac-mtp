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
        // The prototype is deliberately read-only. For folders this bit is also
        // exposed as `allowsContentEnumerating` by FileProvider.
        [.allowsReading]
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
            switch fileExtension {
            case "txt":
                return .plainText
            case "jpg", "jpeg":
                return .jpeg
            default:
                return UTType(filenameExtension: fileExtension) ?? .data
            }
        }
    }

    var documentSize: NSNumber? {
        model?.size.map(NSNumber.init(value:))
    }

    var creationDate: Date? {
        Date(timeIntervalSince1970: 1_735_689_600)
    }

    var contentModificationDate: Date? {
        model?.modificationDate ?? creationDate
    }

    var isUploaded: Bool {
        true
    }
}
