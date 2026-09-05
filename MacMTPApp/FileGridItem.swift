import AppKit

/// One reused cell in `FileGridView`'s collection view. AppKit recycles a
/// small, fixed pool of these as the grid scrolls rather than instantiating
/// one per item, which is the point of using `NSCollectionView` at all.
@MainActor
final class FileGridItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("FileGridItem")

    /// The cell's footprint, kept here rather than in `FileGridView` because
    /// the constraints below are what actually fit inside it.
    static let cellSize = NSSize(width: 116, height: 136)

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter
    }()

    private let highlightView = NSView()
    private let thumbnailView = ThumbnailView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var thumbnailTask: Task<Void, Never>?
    private var currentItemID: MTPItemID?
    private var trackingArea: NSTrackingArea?
    private var isHovering = false

    override func loadView() {
        let container = NSView()

        highlightView.wantsLayer = true
        highlightView.layer?.cornerRadius = 8
        highlightView.layer?.backgroundColor = .clear
        highlightView.translatesAutoresizingMaskIntoConstraints = false

        thumbnailView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailView.wantsLayer = true
        thumbnailView.layer?.cornerRadius = 4
        thumbnailView.layer?.masksToBounds = true
        thumbnailView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.alignment = .center
        nameLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 2
        nameLabel.usesSingleLineMode = false
        nameLabel.cell?.wraps = true
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.alignment = .center
        detailLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize - 1)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(highlightView)
        container.addSubview(thumbnailView)
        container.addSubview(nameLabel)
        container.addSubview(detailLabel)

        NSLayoutConstraint.activate([
            highlightView.topAnchor.constraint(equalTo: container.topAnchor, constant: 2),
            highlightView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -2),
            highlightView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            highlightView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),

            thumbnailView.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            thumbnailView.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            thumbnailView.widthAnchor.constraint(equalToConstant: 64),
            thumbnailView.heightAnchor.constraint(equalToConstant: 64),

            nameLabel.topAnchor.constraint(equalTo: thumbnailView.bottomAnchor, constant: 6),
            nameLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),

            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            detailLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
            detailLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -4),
        ])

        view = container
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        if let trackingArea {
            view.removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: view.bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self
        )
        view.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        updateHighlight()
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        updateHighlight()
    }

    override var isSelected: Bool {
        didSet { updateHighlight() }
    }

    private func updateHighlight() {
        let color: NSColor = isSelected
            ? .selectedContentBackgroundColor.withAlphaComponent(0.85)
            : (isHovering ? .unemphasizedSelectedContentBackgroundColor : .clear)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = isHovering || isSelected ? 0 : 0.12
            highlightView.layer?.backgroundColor = color.cgColor
        }
        nameLabel.textColor = isSelected ? .white : .labelColor
        // The secondary line has to lighten too, or it disappears into the
        // filled selection.
        detailLabel.textColor = isSelected
            ? NSColor.white.withAlphaComponent(0.75)
            : .secondaryLabelColor
    }

    func configure(with item: MTPItem, session: FileBrowserSession) {
        currentItemID = item.id
        nameLabel.stringValue = item.name
        detailLabel.stringValue = Self.detailText(for: item)
        isHovering = false
        updateHighlight()

        showIcon(Self.placeholderIcon(for: item))

        thumbnailTask?.cancel()
        guard item.kind == .file else { return }
        thumbnailTask = Task { [weak self] in
            let data = await session.thumbnail(for: item)
            guard !Task.isCancelled, self?.currentItemID == item.id,
                  let data, let image = NSImage(data: data) else { return }
            self?.showThumbnail(image)
        }
    }

    private static func placeholderIcon(for item: MTPItem) -> NSImage {
        switch item.kind {
        case .storage: FileIcons.storageIcon()
        case .folder: FileIcons.folderIcon()
        case .file: FileIcons.fileIcon(forName: item.name)
        }
    }

    private static func detailText(for item: MTPItem) -> String {
        guard item.kind == .file, let size = item.size else { return "" }
        return sizeFormatter.string(fromByteCount: Int64(clamping: size))
    }

    /// A type icon fills the cell's square on its own; it gets no border,
    /// which would box in an already-shaped glyph.
    private func showIcon(_ image: NSImage?) {
        thumbnailView.image = image
        thumbnailView.isFramed = false
    }

    /// A real preview is a photo, so it gets Finder's hairline frame to
    /// separate a light image from a light background.
    private func showThumbnail(_ image: NSImage) {
        thumbnailView.image = image
        thumbnailView.isFramed = true
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailTask?.cancel()
        thumbnailTask = nil
        currentItemID = nil
        showIcon(nil)
        nameLabel.stringValue = ""
        detailLabel.stringValue = ""
        isHovering = false
        highlightView.layer?.backgroundColor = .clear
    }
}

/// The cell's image well. It owns its own hairline frame because a
/// `CGColor` is resolved once and doesn't follow the system appearance —
/// only a view is told when light and dark swap, and `NSCollectionViewItem`
/// isn't a view.
private final class ThumbnailView: NSImageView {
    var isFramed = false {
        didSet {
            guard isFramed != oldValue else { return }
            applyFrameColor()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFrameColor()
    }

    private func applyFrameColor() {
        layer?.borderWidth = isFramed ? 1 : 0
        guard isFramed else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.cgColor
        }
    }
}
