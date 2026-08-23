@preconcurrency import FileProvider
import Foundation
import UniformTypeIdentifiers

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

        // A photo taken on the phone belongs to no Finder request, so the only
        // way it reaches a window someone is looking at is the change feed.
        backend.observeChanges { [weak self] folders in
            self?.deviceReportedChanges(to: folders)
        }

        ProviderLog.lifecycle.info(
            "Initialized \(backendDescription, privacy: .public), domain \(domain.identifier.rawValue, privacy: .public)"
        )
    }

    /// Queues a re-read of the folders the device changed under us and asks the
    /// system to come and collect it.
    ///
    /// This is the same hand-off an enumeration uses when it serves a stale
    /// folder — the working set is the one channel a replicated provider is
    /// pulled for changes on — so the diffing, the batching, and the reporting
    /// are all already there. What the device adds is a reason to start it that
    /// nobody asked for.
    private func deviceReportedChanges(to folders: Set<MTPItemID>) {
        guard !folders.isEmpty else { return }
        for folder in folders {
            remainders.armRefresh(folder)
        }
        guard let manager else { return }
        manager.signalEnumerator(for: .workingSet) { error in
            guard let error else { return }
            // The folders stay as they were until Finder next reopens them,
            // which is the same place a missed signal always leaves them.
            ProviderLog.enumeration.error(
                "Could not signal \(folders.count, privacy: .public) device-changed folder(s): \(error.localizedDescription, privacy: .public)"
            )
        }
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
        let progress = Progress(totalUnitCount: 1)
        let name = itemTemplate.filename
        let parentIdentifier = itemTemplate.parentItemIdentifier
        let isFolder = itemTemplate.contentType?.conforms(to: .folder) ?? false

        // The domain root holds storages, which are device hardware rather than
        // objects. Nothing can be created beside them.
        guard let parentID = MTPItemID(fileProviderIdentifier: parentIdentifier.rawValue) else {
            completionHandler(
                nil,
                [],
                false,
                FileProviderSupport.unsupported(
                    "New items have to be created inside a storage on the device."
                )
            )
            progress.completedUnitCount = 1
            return progress
        }

        // A file with no bytes to send is either a folder, or the system
        // re-importing something it already believes exists. Neither is an
        // upload, and there is nothing to invent for the third case.
        guard isFolder || url != nil || options.contains(.mayAlreadyExist) else {
            completionHandler(
                nil,
                [],
                false,
                FileProviderSupport.unsupported(
                    "A file needs its contents before it can be created on an MTP device."
                )
            )
            progress.completedUnitCount = 1
            return progress
        }

        let backend = self.backend
        let destination = parentID.appending(name)
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(nil, [], false, FileProviderSupport.cancelled)
            progress.completedUnitCount = 1
            return progress
        }
        let taskRegistry = self.taskRegistry

        // Sized and named before the send starts, for the same reason downloads
        // are: a phone can take seconds to accept the first byte, and that is
        // exactly when somebody wants to see that anything is happening.
        //
        // Nothing is reported for a folder or for a re-import with no bytes to
        // send. Neither moves anything over USB, and a row that appears and
        // completes in the same instant is noise in a panel whose whole job is
        // to show the part that takes time.
        let uploadSize = url.flatMap(Self.fileSize(of:)) ?? 0
        let reporter = (isFolder || url == nil) ? nil : transferReporter
        let transferID = reporter?.begin(
            itemName: name,
            direction: .upload,
            totalBytes: uploadSize
        )
        let transfer = Self.makeTransferProgress(
            reporting: progress,
            to: reporter,
            as: transferID
        )

        ProviderLog.lifecycle.info(
            "Creating \(isFolder ? "folder" : "file", privacy: .public) \(destination.rawValue, privacy: .public)"
        )

        let task = Task {
            defer {
                progress.totalUnitCount = max(progress.totalUnitCount, 1)
                progress.completedUnitCount = progress.totalUnitCount
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()

                // A re-import of something already on the phone is answered
                // with what is there. Sending it again would duplicate the
                // object, and on this provider a duplicate name is a duplicate
                // identifier.
                if options.contains(.mayAlreadyExist),
                   let existing = try? await backend.item(for: destination) {
                    completion.value(FileProviderItem(model: existing), [], false, nil)
                    if let transferID { reporter?.finish(transferID, state: .completed) }
                    return
                }

                let created: MTPItem
                if isFolder {
                    created = try await backend.createFolder(named: name, in: parentID)
                } else {
                    guard let url else {
                        throw FileProviderSupport.unsupported(
                            "A file needs its contents before it can be created on an MTP device."
                        )
                    }
                    created = try await withTaskCancellationHandler {
                        try await backend.createFile(
                            named: name,
                            in: parentID,
                            from: url,
                            progress: transfer
                        )
                    } onCancel: {
                        transfer.cancel()
                    }
                }
                try Task.checkCancellation()

                // The identifier handed back is this provider's, derived from
                // the path the object now occupies, not the placeholder the
                // system put in the template.
                completion.value(FileProviderItem(model: created), [], false, nil)
                if let transferID { reporter?.finish(transferID, state: .completed) }
                ProviderLog.lifecycle.info(
                    "Created \(created.id.rawValue, privacy: .public)"
                )
            } catch {
                if let transferID {
                    Self.report(error, for: transferID, to: reporter, transfer: transfer)
                }
                ProviderLog.lifecycle.error(
                    "Could not create \(destination.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completion.value(
                    nil,
                    [],
                    false,
                    await Self.creationError(error, at: destination, backend: backend)
                )
            }
        }
        token.install(task)
        progress.cancellationHandler = { token.cancel() }
        return progress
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
        let progress = Progress(totalUnitCount: 1)
        let identifier = item.itemIdentifier

        // Everything MTP has no way to express is reported back unchanged.
        // Returning the same set the system asked for is how a provider says
        // "not supported", and stops it being asked again for this item.
        let supported: NSFileProviderItemFields = [
            .contents,
            .filename,
            .parentItemIdentifier,
        ]
        let stillPending = changedFields.subtracting(supported)
        let applicable = changedFields.intersection(supported)

        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            completionHandler(nil, changedFields, false, FileProviderSupport.noSuchItem(identifier))
            progress.completedUnitCount = 1
            return progress
        }

        guard !applicable.isEmpty else {
            // Nothing here is ours to apply. Answer with the item as it stands
            // rather than failing, so the system records the fields as handled.
            let backend = self.backend
            let completion = UncheckedSendable(value: completionHandler)
            guard let token = taskRegistry.begin() else {
                completionHandler(nil, changedFields, false, FileProviderSupport.cancelled)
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
                    completion.value(FileProviderItem(model: model), stillPending, false, nil)
                } catch {
                    completion.value(
                        nil,
                        changedFields,
                        false,
                        FileProviderSupport.bridge(error, itemIdentifier: identifier)
                    )
                }
            }
            token.install(task)
            progress.cancellationHandler = { token.cancel() }
            return progress
        }

        let wantsNewContents = applicable.contains(.contents) && newContents != nil
        let wantsRelocation = applicable.contains(.filename)
            || applicable.contains(.parentItemIdentifier)
        let targetName = item.filename
        let targetParentIdentifier = item.parentItemIdentifier

        guard !wantsRelocation
            || MTPItemID(fileProviderIdentifier: targetParentIdentifier.rawValue) != nil
        else {
            // Only the domain root and the trash decode to nothing here, and
            // neither can hold an MTP object.
            completionHandler(
                nil,
                changedFields,
                false,
                FileProviderSupport.unsupported(
                    "Items can only be moved inside a storage on the device."
                )
            )
            progress.completedUnitCount = 1
            return progress
        }
        let targetParentID = MTPItemID(fileProviderIdentifier: targetParentIdentifier.rawValue)

        let backend = self.backend
        let completion = UncheckedSendable(value: completionHandler)
        guard let token = taskRegistry.begin() else {
            completionHandler(nil, changedFields, false, FileProviderSupport.cancelled)
            progress.completedUnitCount = 1
            return progress
        }
        let taskRegistry = self.taskRegistry

        let uploadSize = wantsNewContents ? (newContents.flatMap(Self.fileSize(of:)) ?? 0) : 0
        let reporter = wantsNewContents ? transferReporter : nil
        let transferID = reporter?.begin(
            itemName: targetName,
            direction: .upload,
            totalBytes: uploadSize
        )
        let transfer = Self.makeTransferProgress(
            reporting: progress,
            to: reporter,
            as: transferID
        )

        ProviderLog.lifecycle.info(
            "Modifying \(identifier.rawValue, privacy: .public): \(String(describing: applicable), privacy: .public)"
        )

        let task = Task {
            defer {
                progress.totalUnitCount = max(progress.totalUnitCount, 1)
                progress.completedUnitCount = progress.totalUnitCount
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()
                var current = try await backend.item(for: itemID)

                // Contents first, while the object is still where both sides
                // agree it is. A move that follows carries the new bytes with
                // it; the other order would send bytes to a path the system has
                // not been told about yet.
                if wantsNewContents, let newContents {
                    current = try await withTaskCancellationHandler {
                        try await backend.replaceContents(
                            of: current.id,
                            from: newContents,
                            progress: transfer
                        )
                    } onCancel: {
                        transfer.cancel()
                    }
                    try Task.checkCancellation()
                }

                if wantsRelocation, let targetParentID {
                    current = try await backend.moveItem(
                        current.id,
                        toParent: targetParentID,
                        named: targetName
                    )
                }

                // The identifier in this reply is not always the one that came
                // in: identity here is the path, so a rename or a move produces
                // a different item identifier for the same object. File
                // Provider reads a changed identifier as a merge — it keeps the
                // item named in the reply and drops the other from disk — which
                // is exactly the outcome wanted. See the note on identity in
                // MTPItemID.
                completion.value(FileProviderItem(model: current), stillPending, false, nil)
                if let transferID { reporter?.finish(transferID, state: .completed) }
                ProviderLog.lifecycle.info(
                    "Modified \(identifier.rawValue, privacy: .public) into \(current.id.rawValue, privacy: .public)"
                )
            } catch {
                if let transferID {
                    Self.report(error, for: transferID, to: reporter, transfer: transfer)
                }
                ProviderLog.lifecycle.error(
                    "Could not modify \(identifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completion.value(
                    nil,
                    changedFields,
                    false,
                    FileProviderSupport.bridge(error, itemIdentifier: identifier)
                )
            }
        }
        token.install(task)
        progress.cancellationHandler = { token.cancel() }
        return progress
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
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

        // This domain has no trash, so the system converts a Finder delete into
        // this call directly and Finder warns that the item goes immediately.
        // There is no undo below this line: MTP has no recycle bin either.
        ProviderLog.lifecycle.info("Deleting \(identifier.rawValue, privacy: .public)")

        let task = Task {
            defer {
                progress.completedUnitCount = 1
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()
                try await backend.deleteItem(
                    itemID,
                    recursive: options.contains(.recursive)
                )
                completion.value(nil)
                ProviderLog.lifecycle.info("Deleted \(identifier.rawValue, privacy: .public)")
            } catch let error as MTPBackendError {
                switch error {
                case .itemNotFound:
                    // Already gone is the outcome that was asked for.
                    completion.value(nil)
                case .writeUnsupported:
                    // A storage, or a backend that cannot write at all. Refusing
                    // the deletion puts the item back on disk instead of leaving
                    // Finder showing a row that no longer exists anywhere.
                    if let model = try? await backend.item(for: itemID) {
                        completion.value(
                            NSError.fileProviderErrorForRejectedDeletion(
                                of: FileProviderItem(model: model)
                            )
                        )
                    } else {
                        completion.value(
                            FileProviderSupport.bridge(error, itemIdentifier: identifier)
                        )
                    }
                default:
                    ProviderLog.lifecycle.error(
                        "Could not delete \(identifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                    )
                    completion.value(
                        FileProviderSupport.bridge(error, itemIdentifier: identifier)
                    )
                }
            } catch {
                completion.value(FileProviderSupport.bridge(error, itemIdentifier: identifier))
            }
        }
        token.install(task)
        progress.cancellationHandler = {
            token.cancel()
        }
        return progress
    }

    /// Turns a backend failure into the error File Provider needs.
    ///
    /// A name collision is the one case that carries a payload: the system can
    /// resolve it by bouncing one of the two items aside, but only if it is
    /// handed the item already sitting there.
    private static func creationError(
        _ error: any Error,
        at destination: MTPItemID,
        backend: any MTPBackend
    ) async -> NSError {
        let identifier = NSFileProviderItemIdentifier(destination.fileProviderIdentifier)
        guard let backendError = error as? MTPBackendError,
              case .nameInUse = backendError,
              let existing = try? await backend.item(for: destination)
        else {
            return FileProviderSupport.bridge(error, itemIdentifier: identifier)
        }
        return FileProviderSupport.collision(with: FileProviderItem(model: existing))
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

    private static func fileSize(of url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))
            .flatMap { ($0[.size] as? NSNumber)?.uint64Value }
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
}
