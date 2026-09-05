import AppKit
import Foundation

/// What a browser session needs from `MTPDeviceDiscoveryController`, kept as
/// a protocol so this file can compile without it — and therefore without
/// libmtp — for use by `MacMTPTests`.
@MainActor
protocol DeviceAccessCoordinator: AnyObject {
    func setDeviceAccessSuspended(_ suspended: Bool)
}

/// One open connection to a device's MTP backend, driving an in-app file
/// browser window. Owns the only `MTPDeviceSession`/`LibMTPBackend` pair in
/// the process for as long as it's open, so `MTPDeviceDiscoveryController` is
/// told to stand down for the duration.
@MainActor
final class FileBrowserSession: ObservableObject {
    struct Breadcrumb: Identifiable, Equatable {
        let id: MTPItemID
        let name: String
    }

    private enum Location: Equatable {
        case root
        case folder(MTPItemID)
    }

    let device: MTPDeviceDescriptor

    @Published private(set) var breadcrumbs: [Breadcrumb] = []
    @Published private(set) var items: [MTPItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published var errorMessage: String?

    private let backend: any MTPBackend
    private let discoveryController: any DeviceAccessCoordinator
    /// Items fetched per page. A folder is paged in as the user scrolls,
    /// never fetched whole up front — a phone's camera roll can hold tens of
    /// thousands of entries.
    private let pageSize: Int
    private var location: Location = .root
    /// The offset the next page starts at, or `nil` once a folder is
    /// exhausted (or for `.root`, which never pages: a device's storages are
    /// always few).
    private var nextOffset: Int?
    private var thumbnailCache: [MTPItemID: Data?] = [:]
    private var downloadedTempDirectories: Set<URL> = []

    /// How near the end of what's loaded a row must be before it's worth
    /// fetching the next page — far enough ahead that a fast scroll never
    /// outruns the fetch and hits a visible gap.
    private var loadMoreThreshold: Int { max(1, pageSize / 5) }

    /// Internal rather than private so `MacMTPTests` can drive a session
    /// directly against `FakeMTPBackend`, with no USB involved. Connecting to
    /// a real device is `start(for:discoveryController:)`, in
    /// `FileBrowserSession+Live.swift`. `pageSize` defaults to a production
    /// value; tests pass a small one to exercise pagination against a small
    /// fixture.
    init(
        device: MTPDeviceDescriptor,
        backend: any MTPBackend,
        discoveryController: any DeviceAccessCoordinator,
        pageSize: Int = 200
    ) {
        self.device = device
        self.backend = backend
        self.discoveryController = discoveryController
        self.pageSize = pageSize
    }

    func teardown() {
        discoveryController.setDeviceAccessSuspended(false)
        for directory in downloadedTempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        downloadedTempDirectories.removeAll()
    }

    func navigate(into item: MTPItem) async {
        guard item.kind.isContainer else { return }
        breadcrumbs.append(Breadcrumb(id: item.id, name: item.name))
        location = .folder(item.id)
        await load()
    }

    func navigateUp() async {
        guard !breadcrumbs.isEmpty else { return }
        breadcrumbs.removeLast()
        location = breadcrumbs.last.map { .folder($0.id) } ?? .root
        await load()
    }

    func navigateToRoot() async {
        guard !breadcrumbs.isEmpty else { return }
        breadcrumbs.removeAll()
        location = .root
        await load()
    }

    func navigate(toBreadcrumb id: MTPItemID) async {
        guard let index = breadcrumbs.firstIndex(where: { $0.id == id }) else { return }
        breadcrumbs.removeSubrange((index + 1)...)
        location = .folder(id)
        await load()
    }

    func refresh() async {
        switch location {
        case .root:
            await load()
        case .folder(let id):
            isLoading = true
            defer { isLoading = false }
            do {
                errorMessage = nil
                let changes = try await backend.refreshListing(of: id)
                guard !changes.isEmpty else { return }
            } catch {
                errorMessage = error.localizedDescription
                return
            }
            await load()
        }
    }

    /// Cached by item so scrolling a grid back into view never re-fetches. A
    /// cached "no thumbnail" answer is stored as `Data?.none`, distinct from
    /// no entry at all, so that answer is remembered too.
    func thumbnail(for item: MTPItem) async -> Data? {
        guard item.kind == .file else { return nil }
        if let cached = thumbnailCache[item.id] { return cached }
        let data: Data?
        do {
            data = try await backend.thumbnail(for: item.id)
        } catch {
            data = nil
        }
        thumbnailCache[item.id] = data
        return data
    }

    /// Downloads a file to a private temp directory and opens it with
    /// whatever app macOS would otherwise use, since this is a viewer, not an
    /// editor. The directory is removed when the session closes.
    func reveal(_ item: MTPItem) async {
        guard item.kind == .file else { return }
        errorMessage = nil
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent(item.name)
            try await backend.fetchContents(of: item.id, to: fileURL, progress: nil)
            downloadedTempDirectories.insert(directory)
            NSWorkspace.shared.open(fileURL)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            errorMessage = error.localizedDescription
        }
    }

    /// Internal rather than private: `start(for:discoveryController:)`, in
    /// `FileBrowserSession+Live.swift`, calls this once after connecting.
    ///
    /// Loads only the first page of a folder. The rest arrives through
    /// `loadMoreIfNeeded(currentItem:)` as the grid scrolls.
    func load() async {
        isLoading = true
        errorMessage = nil
        items = []
        nextOffset = nil
        defer { isLoading = false }
        do {
            switch location {
            case .root:
                items = try await backend.rootItems().sorted(by: MTPItem.precedesInFolderListing)
            case .folder(let id):
                let page = try await backend.childrenPage(of: id, offset: 0, limit: pageSize)
                items = page.items.sorted(by: MTPItem.precedesInFolderListing)
                nextOffset = page.nextOffset
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Fetches the next page once `item` has scrolled near the end of what's
    /// loaded so far. A no-op otherwise, including while a page is already in
    /// flight or the folder has no more to give.
    func loadMoreIfNeeded(currentItem item: MTPItem) async {
        guard case .folder(let parentID) = location, let offset = nextOffset, !isLoadingMore else { return }
        guard items.suffix(loadMoreThreshold).contains(where: { $0.id == item.id }) else { return }

        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await backend.childrenPage(of: parentID, offset: offset, limit: pageSize)
            items = (items + page.items).sorted(by: MTPItem.precedesInFolderListing)
            nextOffset = page.nextOffset
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
