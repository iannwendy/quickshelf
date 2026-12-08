import AppKit
import QuickShelfCore

@MainActor
public final class ShelfItemRowView: NSView {
    public let item: ShelfItem

    private let onRemove: @MainActor (ShelfItemID) -> Void
    private let onBeginDrag: @MainActor (ShelfItemID, NSEvent) -> Void

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let kindBadge = NSTextField(labelWithString: "")
    private let removeButton = NSButton()

    private var mouseDownPoint: NSPoint?
    private var didStartDragForCurrentPress = false
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    public init(
        item: ShelfItem,
        onRemove: @escaping @MainActor (ShelfItemID) -> Void,
        onBeginDrag: @escaping @MainActor (ShelfItemID, NSEvent) -> Void
    ) {
        self.item = item
        self.onRemove = onRemove
        self.onBeginDrag = onBeginDrag
        super.init(frame: NSRect(x: 0, y: 0, width: 256, height: ShelfAppearance.rowHeight))
        setupUI()
        configure(with: item)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var mouseDownCanMoveWindow: Bool {
        false
    }

    override public func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        switch item.payload {
        case .file(let filePayload):
            let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(handleRevealInFinder), keyEquivalent: "")
            revealItem.target = self
            revealItem.isEnabled = FileManager.default.fileExists(atPath: filePayload.url.path)
            menu.addItem(revealItem)

            let copyPathItem = NSMenuItem(title: "Copy Path", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyPathItem.target = self
            menu.addItem(copyPathItem)
        case .url:
            let copyURLItem = NSMenuItem(title: "Copy URL", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyURLItem.target = self
            menu.addItem(copyURLItem)
        case .text:
            let copyTextItem = NSMenuItem(title: "Copy Text", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyTextItem.target = self
            menu.addItem(copyTextItem)
        case .image:
            let copyImageItem = NSMenuItem(title: "Copy Image", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyImageItem.target = self
            menu.addItem(copyImageItem)
        }

        menu.addItem(.separator())
        let removeMenuItem = NSMenuItem(title: "Remove from Shelf", action: #selector(handleRemoveTapped), keyEquivalent: "")
        removeMenuItem.target = self
        menu.addItem(removeMenuItem)
        return menu
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override public func layout() {
        super.layout()
        updateAppearanceColors()
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateAppearanceColors()
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateAppearanceColors()
    }

    override public func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if removeButton.frame.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        mouseDownPoint = localPoint
        didStartDragForCurrentPress = false
    }

    override public func mouseDragged(with event: NSEvent) {
        guard !didStartDragForCurrentPress, let startPoint = mouseDownPoint else {
            return
        }
        let currentPoint = convert(event.locationInWindow, from: nil)
        let distance = hypot(currentPoint.x - startPoint.x, currentPoint.y - startPoint.y)
        if distance >= 4.0 {
            didStartDragForCurrentPress = true
            onBeginDrag(item.id, event)
        }
    }

    override public func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        didStartDragForCurrentPress = false
        super.mouseUp(with: event)
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = ShelfAppearance.rowCornerRadius
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6.0
        iconView.layer?.masksToBounds = true

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = ShelfAppearance.itemTitleFont
        titleLabel.textColor = ShelfAppearance.primaryTextColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = ShelfAppearance.subtitleFont
        subtitleLabel.textColor = ShelfAppearance.secondaryTextColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        kindBadge.translatesAutoresizingMaskIntoConstraints = false
        kindBadge.font = ShelfAppearance.badgeFont
        kindBadge.alignment = .center
        kindBadge.wantsLayer = true
        kindBadge.layer?.cornerRadius = 4.0
        kindBadge.layer?.masksToBounds = true
        kindBadge.setContentHuggingPriority(.required, for: .horizontal)

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.bezelStyle = .inline
        removeButton.isBordered = false
        removeButton.title = "×"
        removeButton.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.toolTip = "Remove from shelf"
        removeButton.setAccessibilityLabel("Remove \(item.title)")
        removeButton.target = self
        removeButton.action = #selector(handleRemoveTapped)
        removeButton.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(textStack)
        addSubview(kindBadge)
        addSubview(removeButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ShelfAppearance.rowHeight),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: kindBadge.leadingAnchor, constant: -6),

            kindBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            kindBadge.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: -4),
            kindBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 34),

            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            removeButton.widthAnchor.constraint(equalToConstant: 22),
            removeButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        updateAppearanceColors()
    }

    private func configure(with item: ShelfItem) {
        titleLabel.stringValue = item.title

        switch item.availability {
        case .available:
            subtitleLabel.stringValue = item.subtitle
            subtitleLabel.textColor = ShelfAppearance.secondaryTextColor
        case .missing(let reason):
            subtitleLabel.stringValue = "Missing: \(reason)"
            subtitleLabel.textColor = .systemRed
        }

        let badgeText: String
        switch item.payload {
        case .file(let filePayload):
            badgeText = filePayload.isDirectory ? "DIR" : "FILE"
            iconView.image = NSWorkspace.shared.icon(forFile: filePayload.url.path)
            iconView.contentTintColor = nil
        case .text:
            badgeText = "TXT"
            iconView.image = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: "Text")
            iconView.contentTintColor = ShelfAppearance.accentColor(for: .text)
        case .image(let imagePayload):
            badgeText = "IMG"
            if let thumbnail = NSImage(data: imagePayload.pngData) {
                iconView.image = thumbnail
                iconView.contentTintColor = nil
            } else {
                iconView.image = NSImage(systemSymbolName: "photo.fill", accessibilityDescription: "Image")
                iconView.contentTintColor = ShelfAppearance.accentColor(for: .image)
            }
        case .url:
            badgeText = "URL"
            iconView.image = NSImage(systemSymbolName: "link", accessibilityDescription: "Link")
            iconView.contentTintColor = ShelfAppearance.accentColor(for: .url)
        }

        let accent = ShelfAppearance.accentColor(for: item.kind)
        kindBadge.stringValue = " \(badgeText) "
        kindBadge.textColor = accent
        kindBadge.layer?.backgroundColor = accent.withAlphaComponent(0.14).cgColor
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = isHovered ? ShelfAppearance.rowHoverBackgroundColor : ShelfAppearance.rowBackgroundColor
            layer?.backgroundColor = color.cgColor
        }
    }

    @objc private func handleRevealInFinder() {
        if case .file(let filePayload) = item.payload {
            NSWorkspace.shared.activateFileViewerSelecting([filePayload.url])
        }
    }

    @objc private func handleCopyPrimaryValue() {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.payload {
        case .file(let filePayload):
            pb.setString(filePayload.url.path, forType: .string)
        case .url(let urlPayload):
            pb.setString(urlPayload.url.absoluteString, forType: .string)
        case .text(let textPayload):
            pb.setString(textPayload.plainText, forType: .string)
        case .image(let imagePayload):
            pb.setData(imagePayload.pngData, forType: .png)
        }
    }

    @objc private func handleRemoveTapped() {
        onRemove(item.id)
    }
}
