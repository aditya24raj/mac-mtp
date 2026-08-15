@preconcurrency import FileProvider
import Foundation

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator, @unchecked Sendable {
    private static let anchor = NSFileProviderSyncAnchor(Data("metadata-snapshot-v4".utf8))
    /// Each page costs a round trip through fileproviderd that measured around
    /// 200 ms on a 1916-item camera folder, while producing the page itself
    /// takes about 2 ms from the in-memory folder snapshot. Fewer, larger pages
    /// is therefore strictly better here; the cap only keeps a single XPC
    /// response bounded for very large folders.
    private static let pageSize = 500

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
            let start = DispatchTime.now()
            do {
                try Task.checkCancellation()
                let result = try await Self.page(
                    for: containerIdentifier,
                    startingAt: page,
                    backend: backend,
                    enumeratesDocument: enumeratesDocument
                )
                try Task.checkCancellation()
                let items: [any NSFileProviderItem] = result.items.map(FileProviderItem.init(model:))
                observer.value.didEnumerate(items)
                observer.value.finishEnumerating(upTo: result.nextPage)
                let elapsed = (DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds)
                    / 1_000_000
                ProviderLog.enumeration.info(
                    "Enumerated \(items.count) stable items for \(containerIdentifier.rawValue, privacy: .public) in \(elapsed) ms"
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
        // Phase 2D is browse-driven, so there is no change feed to replay. An
        // anchor from an older build describes a snapshot this provider can no
        // longer reason about; reporting "no changes" would strand Finder on
        // that stale listing forever. Expiring it asks for a full re-read.
        guard anchor == Self.anchor else {
            ProviderLog.enumeration.info(
                "Expiring stale sync anchor for \(self.containerIdentifier.rawValue, privacy: .public)"
            )
            observer.finishEnumeratingWithError(
                NSError(
                    domain: NSFileProviderErrorDomain,
                    code: NSFileProviderError.syncAnchorExpired.rawValue
                )
            )
            return
        }
        observer.finishEnumeratingChanges(upTo: Self.anchor, moreComing: false)
    }

    func currentSyncAnchor(
        completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void
    ) {
        completionHandler(Self.anchor)
    }

    private struct PageResult {
        let items: [MTPItem]
        let nextPage: NSFileProviderPage?
    }

    private struct PageToken: Codable {
        let offset: Int
    }

    private static func page(
        for containerIdentifier: NSFileProviderItemIdentifier,
        startingAt page: NSFileProviderPage,
        backend: any MTPBackend,
        enumeratesDocument: Bool
    ) async throws -> PageResult {
        if containerIdentifier == .rootContainer {
            return PageResult(items: try await backend.rootItems(), nextPage: nil)
        }

        if containerIdentifier == .workingSet {
            return PageResult(items: try await backend.workingSetItems(), nextPage: nil)
        }

        // File Provider may keep an enumerator on a document as a change
        // subscription. Documents have no immediate children.
        if enumeratesDocument {
            return PageResult(items: [], nextPage: nil)
        }

        guard let itemID = MTPItemID(fileProviderIdentifier: containerIdentifier.rawValue) else {
            throw FileProviderSupport.noSuchItem(containerIdentifier)
        }

        let offset = try pageOffset(from: page)
        let modelPage = try await backend.childrenPage(
            of: itemID,
            offset: offset,
            limit: pageSize
        )
        return PageResult(
            items: modelPage.items,
            nextPage: try modelPage.nextOffset.map(makePage(offset:))
        )
    }

    private static func pageOffset(from page: NSFileProviderPage) throws -> Int {
        let data = page.rawValue
        if data == NSFileProviderPage.initialPageSortedByName as Data
            || data == NSFileProviderPage.initialPageSortedByDate as Data {
            return 0
        }

        let token = try JSONDecoder().decode(PageToken.self, from: data)
        guard token.offset >= 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return token.offset
    }

    private static func makePage(offset: Int) throws -> NSFileProviderPage {
        NSFileProviderPage(rawValue: try JSONEncoder().encode(PageToken(offset: offset)))
    }

}
