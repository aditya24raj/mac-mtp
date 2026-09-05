import AppKit
import SwiftUI

/// An `NSCollectionView`-backed grid, wrapped for SwiftUI.
///
/// Chosen over `LazyVGrid`: a folder can hold thousands of entries, and
/// `NSCollectionView` gives genuine cell reuse — a small fixed pool of
/// `FileGridItem`s recycled as the grid scrolls — the way Finder's own icon
/// view works. `LazyVGrid` only defers *creating* SwiftUI views; it has no
/// reuse pool.
struct FileGridView: NSViewRepresentable {
    @ObservedObject var session: FileBrowserSession
    let onActivate: (MTPItem) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, onActivate: onActivate)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = FileGridItem.cellSize
        layout.minimumInteritemSpacing = 12
        layout.minimumLineSpacing = 12
        layout.sectionInset = NSEdgeInsets(
            top: Metrics.windowInset,
            left: Metrics.windowInset,
            bottom: Metrics.windowInset,
            right: Metrics.windowInset
        )

        let collectionView = NSCollectionView()
        collectionView.collectionViewLayout = layout
        collectionView.isSelectable = true
        collectionView.allowsMultipleSelection = false
        collectionView.backgroundColors = [.textBackgroundColor]
        collectionView.register(FileGridItem.self, forItemWithIdentifier: FileGridItem.reuseIdentifier)
        collectionView.delegate = context.coordinator

        let coordinator = context.coordinator
        let dataSource = NSCollectionViewDiffableDataSource<Int, MTPItemID>(
            collectionView: collectionView
        ) { collectionView, indexPath, itemID in
            let cell = collectionView.makeItem(
                withIdentifier: FileGridItem.reuseIdentifier,
                for: indexPath
            ) as! FileGridItem
            if let item = coordinator.itemsByID[itemID] {
                cell.configure(with: item, session: coordinator.session)
            }
            return cell
        }
        collectionView.dataSource = dataSource
        coordinator.dataSource = dataSource

        let scrollView = NSScrollView()
        scrollView.documentView = collectionView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false

        coordinator.applySnapshot(items: session.items, animated: false)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.session = session
        context.coordinator.onActivate = onActivate
        context.coordinator.applySnapshot(items: session.items, animated: true)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDelegate {
        var session: FileBrowserSession
        var onActivate: (MTPItem) -> Void
        var dataSource: NSCollectionViewDiffableDataSource<Int, MTPItemID>!
        fileprivate var itemsByID: [MTPItemID: MTPItem] = [:]

        init(session: FileBrowserSession, onActivate: @escaping (MTPItem) -> Void) {
            self.session = session
            self.onActivate = onActivate
        }

        func applySnapshot(items: [MTPItem], animated: Bool) {
            itemsByID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
            var snapshot = NSDiffableDataSourceSnapshot<Int, MTPItemID>()
            snapshot.appendSections([0])
            snapshot.appendItems(items.map(\.id), toSection: 0)
            dataSource.apply(snapshot, animatingDifferences: animated)
        }

        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
            guard let indexPath = indexPaths.first,
                  let itemID = dataSource.itemIdentifier(for: indexPath),
                  let item = itemsByID[itemID] else {
                collectionView.deselectItems(at: indexPaths)
                return
            }
            // Deselect on the next runloop turn rather than immediately, so
            // the click's highlight is actually visible for a beat before
            // navigation replaces the grid's contents.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                collectionView.deselectItems(at: indexPaths)
            }
            onActivate(item)
        }

        // The native equivalent of a row's `.onAppear`: only items the
        // collection view actually renders ever trigger this, so it's what
        // pages a folder in as the user scrolls, never up front.
        func collectionView(
            _ collectionView: NSCollectionView,
            willDisplay item: NSCollectionViewItem,
            forRepresentedObjectAt indexPath: IndexPath
        ) {
            guard let itemID = dataSource.itemIdentifier(for: indexPath),
                  let mtpItem = itemsByID[itemID] else { return }
            let session = session
            Task { await session.loadMoreIfNeeded(currentItem: mtpItem) }
        }
    }
}
