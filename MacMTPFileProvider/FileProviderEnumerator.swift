@preconcurrency import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private static let anchor = NSFileProviderSyncAnchor(Data("fake-tree-v1".utf8))

    private let containerIdentifier: NSFileProviderItemIdentifier
    private let backend: any MTPBackend
    private let enumeratesDocument: Bool
    private let taskRegistry = ProviderTaskRegistry()

    init(
        containerIdentifier: NSFileProviderItemIdentifier,
        backend: any MTPBackend,
        enumeratesDocument: Bool = false
    ) {
        self.containerIdentifier = containerIdentifier
        self.backend = backend
        self.enumeratesDocument = enumeratesDocument
        super.init()
    }

    func invalidate() {
        taskRegistry.invalidate()
        ProviderLog.enumeration.debug(
            "Invalidated enumerator for \(self.containerIdentifier.rawValue, privacy: .public)"
        )
    }

    func enumerateItems(
        for observer: NSFileProviderEnumerationObserver,
        startingAt page: NSFileProviderPage
    ) {
        let containerIdentifier = self.containerIdentifier
        let backend = self.backend
        let enumeratesDocument = self.enumeratesDocument
        let observer = UncheckedSendable(value: observer)

        guard let token = taskRegistry.begin() else { return }

        ProviderLog.enumeration.info(
            "Enumerating \(containerIdentifier.rawValue, privacy: .public)"
        )

        let taskRegistry = self.taskRegistry
        let task = Task {
            defer { taskRegistry.finish(token) }
            do {
                try Task.checkCancellation()
                let models = try await Self.models(
                    for: containerIdentifier,
                    backend: backend,
                    enumeratesDocument: enumeratesDocument
                )
                try Task.checkCancellation()
                let items: [any NSFileProviderItem] = models.map(FileProviderItem.init(model:))
                observer.value.didEnumerate(items)
                observer.value.finishEnumerating(upTo: nil)
                ProviderLog.enumeration.info(
                    "Enumerated \(items.count) stable items for \(containerIdentifier.rawValue, privacy: .public)"
                )
            } catch is CancellationError {
                ProviderLog.enumeration.debug(
                    "Cancelled enumeration for \(containerIdentifier.rawValue, privacy: .public)"
                )
            } catch {
                ProviderLog.enumeration.error(
                    "Enumeration failed for \(containerIdentifier.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                observer.value.finishEnumeratingWithError(
                    FileProviderSupport.bridge(error, itemIdentifier: containerIdentifier)
                )
            }
        }
        token.install(task)
    }

    func enumerateChanges(
        for observer: NSFileProviderChangeObserver,
        from anchor: NSFileProviderSyncAnchor
    ) {
        // The fake backend is immutable. A stable anchor and an empty delta are
        // therefore the complete change feed.
        observer.finishEnumeratingChanges(upTo: Self.anchor, moreComing: false)
    }

    func currentSyncAnchor(
        completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void
    ) {
        completionHandler(Self.anchor)
    }

    private static func models(
        for containerIdentifier: NSFileProviderItemIdentifier,
        backend: any MTPBackend,
        enumeratesDocument: Bool
    ) async throws -> [MTPItem] {
        if containerIdentifier == .rootContainer {
            return try await backend.rootItems()
        }

        if containerIdentifier == .workingSet {
            return try await allItems(from: backend)
        }

        // File Provider may keep an enumerator on a document as a change
        // subscription. Documents have no immediate children.
        if enumeratesDocument {
            return []
        }

        guard let itemID = MTPItemID(fileProviderIdentifier: containerIdentifier.rawValue) else {
            throw FileProviderSupport.noSuchItem(containerIdentifier)
        }

        return try await backend.children(of: itemID)
    }

    private static func allItems(from backend: any MTPBackend) async throws -> [MTPItem] {
        var result: [MTPItem] = []
        var pending = try await backend.rootItems()
        var index = 0

        while index < pending.count {
            try Task.checkCancellation()
            let item = pending[index]
            index += 1
            result.append(item)

            if item.kind.isContainer {
                pending.append(contentsOf: try await backend.children(of: item.id))
            }
        }

        return result
    }
}
