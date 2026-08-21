@preconcurrency import FileProvider
import Foundation

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension,
    NSFileProviderThumbnailing, @unchecked Sendable
{
    private let domain: NSFileProviderDomain
    private let manager: NSFileProviderManager?
    private let backend: any MTPBackend
    private let taskRegistry = ProviderTaskRegistry()
    /// Shared by every enumerator in the domain: folders record what they
    /// withheld, and the working set is what delivers it.
    private let remainders = FolderRemainderQueue()
    /// Carries transfer progress in both directions to the containing app's
    /// Transfers panel, because Finder's copy sheet shows none. Absent only when the App Group
    /// is unavailable, which no transfer depends on.
    private let transferReporter: TransferReporter?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        manager = NSFileProviderManager(for: domain)
        let domainIdentifier = domain.identifier.rawValue
        let backendDescription: String

        if let fakeDevice = FakeDeviceDescriptor.matching(
            domainIdentifierRawValue: domainIdentifier
        ) {
            backend = FakeMTPBackend(device: fakeDevice)
            backendDescription = "fake device \(fakeDevice.displayName)"
        } else if MTPDeviceDescriptor.matches(domainIdentifierRawValue: domainIdentifier) {
            do {
                let registry = try MTPDeviceRegistry.live()
                if let realDevice = try registry.device(forDomainIdentifier: domainIdentifier) {
                    backend = LibMTPBackend(
                        device: realDevice,
                        metadataSnapshotURL: registry.metadataSnapshotURL(for: realDevice)
                    )
                    backendDescription = "real device \(realDevice.displayName)"
                } else {
                    backend = UnavailableMTPBackend(
                        detail: "No saved descriptor matches this File Provider domain."
                    )
                    backendDescription = "missing real-device descriptor"
                }
            } catch {
                backend = UnavailableMTPBackend(detail: error.localizedDescription)
                backendDescription = "unavailable real-device registry"
            }
        } else if PlaceholderDomain.matches(domainIdentifierRawValue: domainIdentifier) {
            // macOS enumerates hidden domains too, so this one needs a root to
            // answer with rather than an error to repeat.
            backend = EmptyMTPBackend()
            backendDescription = "hidden placeholder domain"
        } else {
            backend = UnavailableMTPBackend(detail: "This File Provider domain is unknown.")
            backendDescription = "unknown domain"
        }

        transferReporter = (try? MTPTransferActivityStore.live()).map { store in
            TransferReporter(
                store: store,
                domainIdentifier: domainIdentifier,
                deviceName: domain.displayName
            )
        }
        super.init()

        ProviderLog.lifecycle.info(
            "Initialized \(backendDescription, privacy: .public), domain \(domain.identifier.rawValue, privacy: .public)"
        )
    }

    func invalidate() {
        taskRegistry.invalidate()
        backend.invalidate()
        remainders.removeAll()
        transferReporter?.invalidate()
        ProviderLog.lifecycle.info(
            "Invalidating extension for domain \(self.domain.identifier.rawValue, privacy: .public)"
        )
    }

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)

        ProviderLog.lookup.info("Looking up \(identifier.rawValue, privacy: .public)")

        if identifier == .rootContainer {
            completionHandler(FileProviderItem(rootDisplayName: domain.displayName), nil)
            progress.completedUnitCount = 1
            return progress
        }

        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            completionHandler(nil, FileProviderSupport.noSuchItem(identifier))
            progress.completedUnitCount = 1
            return progress
        }

        let backend = self.backend
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(nil, FileProviderSupport.cancelled)
            progress.completedUnitCount = 1
            return progress
        }
        let taskRegistry = self.taskRegistry
        let task = Task {
            defer {
                progress.completedUnitCount = 1
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()
                let model = try await backend.item(for: itemID)
                try Task.checkCancellation()
                completion.value(FileProviderItem(model: model), nil)
            } catch {
                completion.value(
                    nil,
                    FileProviderSupport.bridge(error, itemIdentifier: identifier)
                )
            }
        }
        token.install(task)
        progress.cancellationHandler = {
            token.cancel()
        }

        return progress
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        // Byte counts replace this placeholder as soon as the transfer reports
        // its first update, so Finder shows a real copy progress bar.
        let progress = Progress(totalUnitCount: 1)

        guard let itemID = MTPItemID(fileProviderIdentifier: itemIdentifier.rawValue) else {
            completionHandler(nil, nil, FileProviderSupport.noSuchItem(itemIdentifier))
            progress.completedUnitCount = 1
            return progress
        }

        guard let manager else {
            completionHandler(
                nil,
                nil,
                FileProviderSupport.unsupported("No File Provider manager is available for this domain.")
            )
            progress.completedUnitCount = 1
            return progress
        }

        let backend = self.backend
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(nil, nil, FileProviderSupport.cancelled)
            progress.completedUnitCount = 1
            return progress
        }
        let taskRegistry = self.taskRegistry
        ProviderLog.fetch.info("Fetching contents for \(itemIdentifier.rawValue, privacy: .public)")

        // Named and sized from the cached metadata rather than from the fetch
        // that follows, so the panel can show the file during the seconds a
        // busy phone can take to produce its first byte. A container is left
        // out entirely: the fetch below rejects one, and a folder has no
        // business appearing in a list of downloads even briefly.
        let cachedItem = backend.cachedItem(for: itemID)
        let reporter = cachedItem?.kind.isContainer == true ? nil : transferReporter
        let transferID = reporter?.begin(
            itemName: cachedItem?.name ?? itemID.name ?? itemIdentifier.rawValue,
            totalBytes: cachedItem?.size ?? 0
        )

        let transfer = Self.makeTransferProgress(
            reporting: progress,
            to: reporter,
            as: transferID
        )

        let task = Task {
            var destination: URL?
            defer {
                progress.totalUnitCount = max(progress.totalUnitCount, 1)
                progress.completedUnitCount = progress.totalUnitCount
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()
                let model = try await backend.item(for: itemID)
                guard !model.kind.isContainer else {
                    throw FileProviderSupport.unsupported("Folders do not have materializable file contents.")
                }

                let temporaryDirectory = try manager.temporaryDirectoryURL()
                let candidate = temporaryDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: false)
                    .appendingPathExtension((model.name as NSString).pathExtension)
                destination = candidate

                try await withTaskCancellationHandler {
                    try await backend.fetchContents(
                        of: itemID,
                        to: candidate,
                        progress: transfer
                    )
                } onCancel: {
                    // Cancelling the task alone cannot interrupt the blocking
                    // libmtp call; this flag is what its progress callback reads.
                    transfer.cancel()
                }
                try Task.checkCancellation()

                completion.value(candidate, FileProviderItem(model: model), nil)
                // A successful callback transfers ownership to File Provider.
                destination = nil
                if let transferID {
                    reporter?.finish(transferID, state: .completed)
                }
                ProviderLog.fetch.info(
                    "Fetched \(itemIdentifier.rawValue, privacy: .public) to the File Provider temporary volume"
                )
            } catch {
                if let destination {
                    try? FileManager.default.removeItem(at: destination)
                }
                if let transferID {
                    Self.report(error, for: transferID, to: reporter, transfer: transfer)
                }
                ProviderLog.fetch.error(
                    "Content fetch failed for \(itemIdentifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completion.value(
                    nil,
                    nil,
                    FileProviderSupport.bridge(error, itemIdentifier: itemIdentifier)
                )
            }
        }
        token.install(task)
        progress.cancellationHandler = {
            token.cancel()
        }

        return progress
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (
            NSFileProviderItem?,
            NSFileProviderItemFields,
            Bool,
            (any Error)?
        ) -> Void
    ) -> Progress {
        ProviderLog.lifecycle.notice("Rejected create request in the read-only prototype")
        completionHandler(
            nil,
            fields,
            false,
            FileProviderSupport.cannotSynchronize(
                itemTemplate.itemIdentifier,
                description: "Creating items is disabled in the read-only provider."
            )
        )
        return completedProgress()
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (
            NSFileProviderItem?,
            NSFileProviderItemFields,
            Bool,
            (any Error)?
        ) -> Void
    ) -> Progress {
        ProviderLog.lifecycle.notice("Rejected modify request in the read-only prototype")
        completionHandler(
            nil,
            changedFields,
            false,
            FileProviderSupport.cannotSynchronize(
                item.itemIdentifier,
                description: "Modifying items is disabled in the read-only provider."
            )
        )
        return completedProgress()
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        ProviderLog.lifecycle.notice("Rejected delete request in the read-only prototype")

        let progress = Progress(totalUnitCount: 1)
        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            // Deleting an already-unknown item is idempotent success according
            // to the replicated extension contract.
            completionHandler(nil)
            progress.completedUnitCount = 1
            return progress
        }

        let backend = self.backend
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(FileProviderSupport.cancelled)
            progress.completedUnitCount = 1
            return progress
        }
        let taskRegistry = self.taskRegistry
        let task = Task {
            defer {
                progress.completedUnitCount = 1
                taskRegistry.finish(token)
            }
            do {
                let model = try await backend.item(for: itemID)
                try Task.checkCancellation()
                completion.value(
                    NSError.fileProviderErrorForRejectedDeletion(
                        of: FileProviderItem(model: model)
                    )
                )
            } catch {
                if let backendError = error as? MTPBackendError,
                   case .itemNotFound = backendError {
                    completion.value(nil)
                } else {
                    completion.value(
                        FileProviderSupport.bridge(error, itemIdentifier: identifier)
                    )
                }
            }
        }
        token.install(task)
        progress.cancellationHandler = {
            token.cancel()
        }
        return progress
    }

    /// Wires one transfer's byte counts into both places they are watched: the
    /// `Progress` the system polls, and the panel in the containing app.
    private static func makeTransferProgress(
        reporting progress: Progress,
        to reporter: TransferReporter?,
        as transferID: String?
    ) -> MTPTransferProgress {
        let reportedProgress = UncheckedSendable(value: progress)
        return MTPTransferProgress { sent, total in
            if let transferID {
                reporter?.update(transferID, transferredBytes: sent, totalBytes: total)
            }
            let progress = reportedProgress.value
            guard total > 0 else { return }
            progress.totalUnitCount = Int64(total)
            progress.completedUnitCount = Int64(min(sent, total))
        }
    }

    private static func report(
        _ error: any Error,
        for transferID: String,
        to reporter: TransferReporter?,
        transfer: MTPTransferProgress
    ) {
        let isCancelled = error is CancellationError || transfer.isCancelled
        reporter?.finish(
            transferID,
            state: isCancelled ? .cancelled : .failed,
            detail: isCancelled ? nil : error.localizedDescription
        )
    }

    /// Without this, macOS renders a folder of photos by materializing every
    /// file through `fetchContents` just to draw an icon. On MTP that is a
    /// multi-megabyte serialized download per thumbnail, which is why a large
    /// camera folder never finished loading.
    func fetchThumbnails(
        for itemIdentifiers: [NSFileProviderItemIdentifier],
        requestedSize size: CGSize,
        perThumbnailCompletionHandler: @escaping (
            NSFileProviderItemIdentifier,
            Data?,
            (any Error)?
        ) -> Void,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))

        let backend = self.backend
        let perThumbnail = UncheckedSendable(value: perThumbnailCompletionHandler)
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(FileProviderSupport.cancelled)
            progress.completedUnitCount = progress.totalUnitCount
            return progress
        }
        let taskRegistry = self.taskRegistry

        ProviderLog.fetch.debug(
            "Fetching \(itemIdentifiers.count, privacy: .public) thumbnail(s)"
        )

        let task = Task {
            let start = DispatchTime.now()
            var served = 0
            defer {
                progress.completedUnitCount = progress.totalUnitCount
                taskRegistry.finish(token)
                let elapsed = (DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds)
                    / 1_000_000
                ProviderLog.fetch.info(
                    "Served \(served, privacy: .public)/\(itemIdentifiers.count, privacy: .public) thumbnails in \(elapsed, privacy: .public) ms"
                )
            }

            for identifier in itemIdentifiers {
                // Finder cancels thumbnails as soon as they scroll out of view.
                // Abandoning promptly is what keeps the single USB queue free.
                if Task.isCancelled {
                    perThumbnail.value(identifier, nil, FileProviderSupport.cancelled)
                    progress.completedUnitCount += 1
                    continue
                }

                guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
                    perThumbnail.value(identifier, nil, FileProviderSupport.noSuchItem(identifier))
                    progress.completedUnitCount += 1
                    continue
                }

                do {
                    if let data = try await backend.thumbnail(for: itemID) {
                        served += 1
                        perThumbnail.value(identifier, data, nil)
                    } else {
                        // Reporting "no thumbnail" lets the system draw a
                        // generic icon. Never fall back to a full download.
                        perThumbnail.value(
                            identifier,
                            nil,
                            FileProviderSupport.unsupported(
                                "This device provides no thumbnail for the item."
                            )
                        )
                    }
                } catch {
                    perThumbnail.value(
                        identifier,
                        nil,
                        FileProviderSupport.bridge(error, itemIdentifier: identifier)
                    )
                }
                progress.completedUnitCount += 1
            }

            completion.value(nil)
        }
        token.install(task)
        progress.cancellationHandler = {
            token.cancel()
        }

        return progress
    }

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> any NSFileProviderEnumerator {
        if containerItemIdentifier == .trashContainer {
            throw FileProviderSupport.unsupported("This domain does not support trash.")
        }

        var enumeratesDocument = false
        if containerItemIdentifier != .rootContainer,
           containerItemIdentifier != .workingSet {
            guard let itemID = MTPItemID(
                fileProviderIdentifier: containerItemIdentifier.rawValue
            ), let item = backend.cachedItem(for: itemID) else {
                throw FileProviderSupport.noSuchItem(containerItemIdentifier)
            }
            enumeratesDocument = !item.kind.isContainer
        }

        ProviderLog.enumeration.debug(
            "Created enumerator for \(containerItemIdentifier.rawValue, privacy: .public)"
        )
        return FileProviderEnumerator(
            containerIdentifier: containerItemIdentifier,
            backend: backend,
            manager: manager,
            remainders: remainders,
            enumeratesDocument: enumeratesDocument
        )
    }

    private func completedProgress() -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.completedUnitCount = 1
        return progress
    }
}
