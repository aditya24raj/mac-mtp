@preconcurrency import FileProvider
import Foundation

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, @unchecked Sendable {
    private let domain: NSFileProviderDomain
    private let manager: NSFileProviderManager?
    private let backend: any MTPBackend
    private let taskRegistry = ProviderTaskRegistry()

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
        } else {
            backend = UnavailableMTPBackend(detail: "This File Provider domain is unknown.")
            backendDescription = "unknown domain"
        }
        super.init()

        ProviderLog.lifecycle.info(
            "Initialized \(backendDescription, privacy: .public), domain \(domain.identifier.rawValue, privacy: .public)"
        )
    }

    func invalidate() {
        taskRegistry.invalidate()
        backend.invalidate()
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

        let task = Task {
            var destination: URL?
            defer {
                progress.completedUnitCount = 1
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

                try await backend.fetchContents(of: itemID, to: candidate)
                try Task.checkCancellation()

                completion.value(candidate, FileProviderItem(model: model), nil)
                // A successful callback transfers ownership to File Provider.
                destination = nil
                ProviderLog.fetch.info(
                    "Fetched \(itemIdentifier.rawValue, privacy: .public) to the File Provider temporary volume"
                )
            } catch {
                if let destination {
                    try? FileManager.default.removeItem(at: destination)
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
            enumeratesDocument: enumeratesDocument
        )
    }

    private func completedProgress() -> Progress {
        let progress = Progress(totalUnitCount: 1)
        progress.completedUnitCount = 1
        return progress
    }
}
