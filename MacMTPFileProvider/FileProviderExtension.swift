@preconcurrency import FileProvider
import Foundation
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension,
    NSFileProviderThumbnailing, NSFileProviderServicing, @unchecked Sendable
{
    private let domain: NSFileProviderDomain
    private let manager: NSFileProviderManager?
    private let backend: any MTPBackend
    private let taskRegistry = ProviderTaskRegistry()
    /// Shared by every enumerator in the domain: folders record what they
    /// withheld, and the working set is what delivers it.
    private let remainders = FolderRemainderQueue()
    /// Carries transfer progress to the containing app's Transfers panel,
    /// because Finder's copy sheet shows none. File Provider brokers the XPC
    /// endpoint exposed alongside it.
    private let transferReporter: TransferReporter
    private let transferService: MTPTransferReportServiceSource

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        manager = NSFileProviderManager(for: domain)
        let domainIdentifier = domain.identifier.rawValue
        let reporter = TransferReporter(
            domainIdentifier: domainIdentifier,
            deviceName: domain.displayName
        )
        transferReporter = reporter
        transferService = MTPTransferReportServiceSource(reporter: reporter)
        let backendDescription: String

        if MTPDeviceDescriptor.matches(domainIdentifierRawValue: domainIdentifier) {
            do {
                if let realDevice = try MTPDeviceDescriptor.fromDomainUserInfo(domain.userInfo),
                   realDevice.domainIdentifierRawValue == domainIdentifier {
                    backend = LibMTPBackend(
                        device: realDevice,
                        metadataSnapshotURL: Self.metadataSnapshotURL(for: realDevice)
                    )
                    backendDescription = "real device \(realDevice.displayName)"
                } else {
                    backend = UnavailableMTPBackend(
                        detail: "No embedded device descriptor matches this File Provider domain."
                    )
                    backendDescription = "missing embedded real-device descriptor"
                }
            } catch {
                backend = UnavailableMTPBackend(detail: error.localizedDescription)
                backendDescription = "invalid embedded real-device descriptor"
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

    /// Metadata is consumed only by this extension. Keeping it in the
    /// extension's sandbox avoids making Finder enumeration depend on
    /// cross-process shared-file state while preserving warm extension restarts.
    private static func metadataSnapshotURL(for device: MTPDeviceDescriptor) -> URL {
        let cacheRoot = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return cacheRoot
            .appendingPathComponent("MTPMetadata", isDirectory: true)
            .appendingPathComponent(device.stableID + "-v3.json", isDirectory: false)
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
        transferReporter.invalidate()
        ProviderLog.lifecycle.info(
            "Invalidating extension for domain \(self.domain.identifier.rawValue, privacy: .public)"
        )
    }

    func supportedServiceSources(
        for itemIdentifier: NSFileProviderItemIdentifier,
        completionHandler: @escaping (
            [any NSFileProviderServiceSource]?,
            (any Error)?
        ) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        completionHandler([transferService], nil)
        progress.completedUnitCount = 1
        return progress
    }

    // MARK: - The shape every request has

    /// Runs one File Provider request.
    ///
    /// Every method below has the same skeleton: hand back a `Progress` at
    /// once, do the work on a task the system can cancel through it, and answer
    /// exactly once. Only `body` and the shape of the reply differ, so those are
    /// the only things each method spells out.
    ///
    /// Errors reach `reply` already translated by `FileProviderSupport.bridge`,
    /// which passes through unchanged anything a body chose to throw in File
    /// Provider's own error domain — that is how a body reports a name
    /// collision or a refused deletion without needing its own error channel.
    private func perform<Value: Sendable>(
        on progress: Progress = Progress(totalUnitCount: 1),
        blaming identifier: NSFileProviderItemIdentifier,
        reporting transfer: TransferReport? = nil,
        body: @escaping @Sendable (any MTPBackend) async throws -> Value,
        reply: @escaping (Result<Value, NSError>) -> Void
    ) -> Progress {
        let reply = UncheckedSendable(value: reply)
        let answer: @Sendable (Result<Value, NSError>) -> Void = { result in
            transfer?.finish(result)
            reply.value(result)
        }

        guard let token = taskRegistry.begin() else {
            answer(.failure(FileProviderSupport.cancelled))
            progress.completedUnitCount = progress.totalUnitCount
            return progress
        }

        let backend = self.backend
        let taskRegistry = self.taskRegistry
        let progressBox = UncheckedSendable(value: progress)
        let task = Task {
            defer {
                let progress = progressBox.value
                progress.totalUnitCount = max(progress.totalUnitCount, 1)
                progress.completedUnitCount = progress.totalUnitCount
                taskRegistry.finish(token)
            }
            do {
                try Task.checkCancellation()
                let value = try await withTaskCancellationHandler {
                    try await body(backend)
                } onCancel: {
                    // Cancelling the task alone cannot interrupt a blocking
                    // libmtp call; this flag is what its progress callback reads.
                    transfer?.progress.cancel()
                }
                answer(.success(value))
            } catch {
                answer(.failure(
                    FileProviderSupport.bridge(error, itemIdentifier: identifier)
                ))
            }
        }
        token.install(task)
        progress.cancellationHandler = { token.cancel() }
        return progress
    }

    /// A request answered without touching the device.
    private static func answered(_ reply: () -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        reply()
        progress.completedUnitCount = 1
        return progress
    }

    // MARK: - Reading

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        ProviderLog.lookup.info("Looking up \(identifier.rawValue, privacy: .public)")

        if identifier == .rootContainer {
            let root = FileProviderItem(rootDisplayName: domain.displayName)
            return Self.answered { completionHandler(root, nil) }
        }
        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            return Self.answered {
                completionHandler(nil, FileProviderSupport.noSuchItem(identifier))
            }
        }

        return perform(blaming: identifier) { backend in
            try await backend.item(for: itemID)
        } reply: { result in
            switch result {
            case .success(let model):
                completionHandler(FileProviderItem(model: model), nil)
            case .failure(let error):
                completionHandler(nil, error)
            }
        }
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        guard let itemID = MTPItemID(fileProviderIdentifier: itemIdentifier.rawValue) else {
            return Self.answered {
                completionHandler(nil, nil, FileProviderSupport.noSuchItem(itemIdentifier))
            }
        }
        guard let manager else {
            return Self.answered {
                completionHandler(nil, nil, FileProviderSupport.unsupported(
                    "No File Provider manager is available for this domain."
                ))
            }
        }

        ProviderLog.fetch.info("Fetching contents for \(itemIdentifier.rawValue, privacy: .public)")

        // Byte counts replace this placeholder as soon as the transfer reports
        // its first update, so Finder shows a real copy progress bar.
        let progress = Progress(totalUnitCount: 1)
        // Named and sized from the cached metadata rather than from the fetch
        // that follows, so the panel can show the file during the seconds a busy
        // phone can take to produce its first byte. A container is left out
        // entirely: the fetch below rejects one, and a folder has no business
        // appearing in a list of downloads even briefly.
        let cached = backend.cachedItem(for: itemID)
        let transfer = (cached?.kind.isContainer == true ? nil : transferReporter).map {
            TransferReport(
                to: $0,
                itemName: cached?.name ?? itemID.name ?? itemIdentifier.rawValue,
                direction: .download,
                totalBytes: cached?.size ?? 0,
                mirroring: progress
            )
        }

        return perform(on: progress, blaming: itemIdentifier, reporting: transfer) { backend in
            let model = try await backend.item(for: itemID)
            guard !model.kind.isContainer else {
                throw FileProviderSupport.unsupported(
                    "Folders do not have materializable file contents."
                )
            }

            let destination = try manager.temporaryDirectoryURL()
                .appendingPathComponent(UUID().uuidString, isDirectory: false)
                .appendingPathExtension((model.name as NSString).pathExtension)
            do {
                try await backend.fetchContents(
                    of: itemID,
                    to: destination,
                    progress: transfer?.progress
                )
                try Task.checkCancellation()
            } catch {
                // Nobody owns this file until a successful reply hands it to
                // File Provider.
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            return (destination, model)
        } reply: { result in
            switch result {
            case .success(let (destination, model)):
                completionHandler(destination, FileProviderItem(model: model), nil)
                ProviderLog.fetch.info(
                    "Fetched \(itemIdentifier.rawValue, privacy: .public) to the File Provider temporary volume"
                )
            case .failure(let error):
                ProviderLog.fetch.error(
                    "Content fetch failed for \(itemIdentifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completionHandler(nil, nil, error)
            }
        }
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
        ProviderLog.fetch.debug(
            "Fetching \(itemIdentifiers.count, privacy: .public) thumbnail(s)"
        )

        let progress = Progress(totalUnitCount: Int64(itemIdentifiers.count))
        let progressBox = UncheckedSendable(value: progress)
        let perThumbnail = UncheckedSendable(value: perThumbnailCompletionHandler)

        // Unlike every other request this one answers many times, so the shared
        // skeleton carries only the final reply and each thumbnail is delivered
        // from inside the body. Cancellation is read rather than thrown: an
        // abandoned batch still owes the system an answer per identifier.
        return perform(on: progress, blaming: .rootContainer) { backend in
            let start = DispatchTime.now()
            var served = 0
            defer {
                let elapsed = DispatchTime.millisecondsSince(start)
                ProviderLog.fetch.info(
                    "Served \(served, privacy: .public)/\(itemIdentifiers.count, privacy: .public) thumbnails in \(elapsed, privacy: .public) ms"
                )
            }

            for identifier in itemIdentifiers {
                defer { progressBox.value.completedUnitCount += 1 }

                // Finder cancels thumbnails as soon as they scroll out of view.
                // Abandoning promptly is what keeps the single USB queue free.
                if Task.isCancelled {
                    perThumbnail.value(identifier, nil, FileProviderSupport.cancelled)
                    continue
                }
                guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
                    perThumbnail.value(identifier, nil, FileProviderSupport.noSuchItem(identifier))
                    continue
                }

                do {
                    guard let data = try await backend.thumbnail(for: itemID) else {
                        // Reporting "no thumbnail" lets the system draw a
                        // generic icon. Never fall back to a full download.
                        perThumbnail.value(identifier, nil, FileProviderSupport.unsupported(
                            "This device provides no thumbnail for the item."
                        ))
                        continue
                    }
                    served += 1
                    perThumbnail.value(identifier, data, nil)
                } catch {
                    perThumbnail.value(
                        identifier,
                        nil,
                        FileProviderSupport.bridge(error, itemIdentifier: identifier)
                    )
                }
            }
        } reply: { result in
            completionHandler(result.failure)
        }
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

    // MARK: - Writing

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
        let name = itemTemplate.filename
        let parentIdentifier = itemTemplate.parentItemIdentifier
        let isFolder = itemTemplate.contentType?.conforms(to: .folder) ?? false

        // The domain root holds storages, which are device hardware rather than
        // objects. Nothing can be created beside them.
        guard let parentID = MTPItemID(fileProviderIdentifier: parentIdentifier.rawValue) else {
            return Self.answered {
                completionHandler(nil, [], false, FileProviderSupport.unsupported(
                    "New items have to be created inside a storage on the device."
                ))
            }
        }
        // A file with no bytes to send is either a folder, or the system
        // re-importing something it already believes exists. Neither is an
        // upload, and there is nothing to invent for the third case.
        guard isFolder || url != nil || options.contains(.mayAlreadyExist) else {
            return Self.answered {
                completionHandler(nil, [], false, FileProviderSupport.unsupported(
                    "A file needs its contents before it can be created on an MTP device."
                ))
            }
        }

        let destination = parentID.appending(name)
        ProviderLog.lifecycle.info(
            "Creating \(isFolder ? "folder" : "file", privacy: .public) \(destination.rawValue, privacy: .public)"
        )

        // Nothing is reported for a folder or for a re-import with no bytes to
        // send. Neither moves anything over USB, and a row that appears and
        // completes in the same instant is noise in a panel whose whole job is
        // to show the part that takes time.
        let progress = Progress(totalUnitCount: 1)
        let transfer = ((isFolder || url == nil) ? nil : transferReporter).map {
            TransferReport(
                to: $0,
                itemName: name,
                direction: .upload,
                totalBytes: url.flatMap(Self.fileSize(of:)) ?? 0,
                mirroring: progress
            )
        }

        return perform(
            on: progress,
            blaming: NSFileProviderItemIdentifier(destination.fileProviderIdentifier),
            reporting: transfer
        ) { backend in
            // A re-import of something already on the phone is answered with
            // what is there. Sending it again would duplicate the object, and on
            // this provider a duplicate name is a duplicate identifier.
            if options.contains(.mayAlreadyExist),
               let existing = try? await backend.item(for: destination) {
                return existing
            }

            do {
                guard !isFolder else {
                    return try await backend.createFolder(named: name, in: parentID)
                }
                guard let url else {
                    throw FileProviderSupport.unsupported(
                        "A file needs its contents before it can be created on an MTP device."
                    )
                }
                return try await backend.createFile(
                    named: name,
                    in: parentID,
                    from: url,
                    progress: transfer?.progress
                )
            } catch MTPBackendError.nameInUse(let taken) {
                // The one failure that carries a payload: the system can resolve
                // a collision by bouncing one of the two items aside, but only if
                // it is handed the item already sitting there.
                guard let existing = try? await backend.item(for: taken) else {
                    throw MTPBackendError.nameInUse(taken)
                }
                throw FileProviderSupport.collision(with: FileProviderItem(model: existing))
            }
        } reply: { result in
            switch result {
            case .success(let created):
                // The identifier handed back is this provider's, derived from
                // the path the object now occupies, not the placeholder the
                // system put in the template.
                completionHandler(FileProviderItem(model: created), [], false, nil)
                ProviderLog.lifecycle.info("Created \(created.id.rawValue, privacy: .public)")
            case .failure(let error):
                ProviderLog.lifecycle.error(
                    "Could not create \(destination.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completionHandler(nil, [], false, error)
            }
        }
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
        let identifier = item.itemIdentifier

        // Everything MTP has no way to express is reported back unchanged.
        // Returning the same set the system asked for is how a provider says
        // "not supported", and stops it being asked again for this item.
        let supported: NSFileProviderItemFields = [.contents, .filename, .parentItemIdentifier]
        let stillPending = changedFields.subtracting(supported)
        let applicable = changedFields.intersection(supported)

        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            return Self.answered {
                completionHandler(
                    nil, changedFields, false, FileProviderSupport.noSuchItem(identifier)
                )
            }
        }

        let wantsNewContents = applicable.contains(.contents) && newContents != nil
        let wantsRelocation = applicable.contains(.filename)
            || applicable.contains(.parentItemIdentifier)
        let targetName = item.filename
        let targetParentID = MTPItemID(
            fileProviderIdentifier: item.parentItemIdentifier.rawValue
        )

        guard !wantsRelocation || targetParentID != nil else {
            // Only the domain root and the trash decode to nothing here, and
            // neither can hold an MTP object.
            return Self.answered {
                completionHandler(nil, changedFields, false, FileProviderSupport.unsupported(
                    "Items can only be moved inside a storage on the device."
                ))
            }
        }

        ProviderLog.lifecycle.info(
            "Modifying \(identifier.rawValue, privacy: .public): \(String(describing: applicable), privacy: .public)"
        )

        let progress = Progress(totalUnitCount: 1)
        let transfer = (wantsNewContents ? transferReporter : nil).map {
            TransferReport(
                to: $0,
                itemName: targetName,
                direction: .upload,
                totalBytes: newContents.flatMap(Self.fileSize(of:)) ?? 0,
                mirroring: progress
            )
        }

        return perform(on: progress, blaming: identifier, reporting: transfer) { backend in
            var current = try await backend.item(for: itemID)
            // Nothing here is ours to apply. Answering with the item as it
            // stands rather than failing is how the system records the fields
            // as handled.
            guard !applicable.isEmpty else { return current }

            // Contents first, while the object is still where both sides agree
            // it is. A move that follows carries the new bytes with it; the
            // other order would send bytes to a path the system has not been
            // told about yet.
            if wantsNewContents, let newContents {
                current = try await backend.replaceContents(
                    of: current.id,
                    from: newContents,
                    progress: transfer?.progress
                )
                try Task.checkCancellation()
            }
            if wantsRelocation, let targetParentID {
                current = try await backend.moveItem(
                    current.id,
                    toParent: targetParentID,
                    named: targetName
                )
            }
            return current
        } reply: { result in
            switch result {
            case .success(let current):
                // The identifier in this reply is not always the one that came
                // in: identity here is the path, so a rename or a move produces
                // a different item identifier for the same object. File Provider
                // reads a changed identifier as a merge — it keeps the item
                // named in the reply and drops the other from disk — which is
                // exactly the outcome wanted. See the note on identity in
                // MTPItemID.
                completionHandler(FileProviderItem(model: current), stillPending, false, nil)
                ProviderLog.lifecycle.info(
                    "Modified \(identifier.rawValue, privacy: .public) into \(current.id.rawValue, privacy: .public)"
                )
            case .failure(let error):
                ProviderLog.lifecycle.error(
                    "Could not modify \(identifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                completionHandler(nil, changedFields, false, error)
            }
        }
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        guard let itemID = MTPItemID(fileProviderIdentifier: identifier.rawValue) else {
            // Deleting an already-unknown item is idempotent success according
            // to the replicated extension contract.
            return Self.answered { completionHandler(nil) }
        }

        // This domain has no trash, so the system converts a Finder delete into
        // this call directly and Finder warns that the item goes immediately.
        // There is no undo below this line: MTP has no recycle bin either.
        ProviderLog.lifecycle.info("Deleting \(identifier.rawValue, privacy: .public)")
        let recursive = options.contains(.recursive)

        return perform(blaming: identifier) { backend in
            do {
                try await backend.deleteItem(itemID, recursive: recursive)
            } catch MTPBackendError.itemNotFound {
                // Already gone is the outcome that was asked for.
            } catch MTPBackendError.writeUnsupported(let detail) {
                // A storage, or a backend that cannot write at all. Refusing the
                // deletion puts the item back on disk instead of leaving Finder
                // showing a row that no longer exists anywhere.
                guard let model = try? await backend.item(for: itemID) else {
                    throw MTPBackendError.writeUnsupported(detail)
                }
                throw NSError.fileProviderErrorForRejectedDeletion(
                    of: FileProviderItem(model: model)
                )
            }
        } reply: { result in
            if let error = result.failure {
                ProviderLog.lifecycle.error(
                    "Could not delete \(identifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            } else {
                ProviderLog.lifecycle.info("Deleted \(identifier.rawValue, privacy: .public)")
            }
            completionHandler(result.failure)
        }
    }

    private static func fileSize(of url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))
            .flatMap { ($0[.size] as? NSNumber)?.uint64Value }
    }
}

/// One transfer's byte counts, wired into both places they are watched: the
/// `Progress` the system polls, and the Transfers panel in the containing app.
///
/// Made only for work that actually moves bytes over USB, which is why every
/// call site builds one through `Optional.map` on the reporter.
private final class TransferReport: Sendable {
    let progress: MTPTransferProgress

    private let reporter: TransferReporter
    private let id: String

    init(
        to reporter: TransferReporter,
        itemName: String,
        direction: MTPTransferSnapshot.Direction,
        totalBytes: UInt64,
        mirroring systemProgress: Progress
    ) {
        self.reporter = reporter
        // Named and sized before the transfer starts, because the seconds a
        // phone can take to produce or accept the first byte are exactly when
        // somebody wants to see that anything is happening.
        id = reporter.begin(
            itemName: itemName,
            direction: direction,
            totalBytes: totalBytes
        )
        let systemProgress = UncheckedSendable(value: systemProgress)
        let id = id
        progress = MTPTransferProgress { [reporter] sent, total in
            reporter.update(id, transferredBytes: sent, totalBytes: total)
            guard total > 0 else { return }
            systemProgress.value.totalUnitCount = Int64(total)
            systemProgress.value.completedUnitCount = Int64(min(sent, total))
        }
    }

    func finish<Value>(_ result: Result<Value, NSError>) {
        guard let error = result.failure else {
            reporter.finish(id, state: .completed)
            return
        }
        let cancelled = progress.isCancelled
            || (error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError)
        reporter.finish(
            id,
            state: cancelled ? .cancelled : .failed,
            detail: cancelled ? nil : error.localizedDescription
        )
    }
}

extension Result {
    /// The error, or `nil` on success — the shape a File Provider completion
    /// handler wants.
    var failure: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
