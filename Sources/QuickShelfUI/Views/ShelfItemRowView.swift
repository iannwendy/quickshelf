import AppKit
import QuickShelfCore

@MainActor
public final class ShelfItemRowView: NSView {
    public private(set) var item: ShelfItem
    public private(set) var isSelected: Bool = false

    private var onRemove: @MainActor (ShelfItemID) -> Void
    private var onBeginDrag: @MainActor (ShelfItemID, NSEvent) -> Void
    private var onSelect: (@MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void)?
    private var onDoubleClick: (@MainActor (ShelfItemID) -> Void)?
    private var onQuickLook: (@MainActor (ShelfItemID) -> Void)?
    private var onRename: (@MainActor (ShelfItemID) -> Void)?
    private var onMoveToTrash: (@MainActor (ShelfItemID) -> Void)?
    private var onOpenWith: (@MainActor (ShelfItemID, URL) -> Void)?

    // P0-05: Every decorative subview uses PassThrough* (hitTest -> nil, mouseDownCanMoveWindow -> false)
    // and every interactive button uses NonMovableControlButton so grabbing an item NEVER drags the window!
    private let iconView = PassThroughImageView(frame: .zero)
    private let titleLabel = PassThroughTextField(frame: .zero)
    private let subtitleLabel = PassThroughTextField(frame: .zero)
    private let kindBadge = PassThroughTextField(frame: .zero)
    private let textStack = PassThroughStackView(frame: .zero)
    private let quickLookButton = NonMovableControlButton(frame: .zero)
    private let removeButton = NonMovableControlButton(frame: .zero)

    private var shelfColor: ShelfColor = .neutral
    private var metadataText: String?
    private var thumbnailToken: UUID?
    private var mouseDownPoint: NSPoint?
    private var didStartDragForCurrentPress = false
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private var quickLookWidthConstraint: NSLayoutConstraint!
    private var quickLookTrailingConstraint: NSLayoutConstraint!

    private var isHeadless: Bool {
        HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    public init(
        item: ShelfItem,
        onRemove: @escaping @MainActor (ShelfItemID) -> Void,
        onBeginDrag: @escaping @MainActor (ShelfItemID, NSEvent) -> Void,
        isSelected: Bool = false,
        metadataText: String? = nil,
        onSelect: (@MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void)? = nil,
        onDoubleClick: (@MainActor (ShelfItemID) -> Void)? = nil,
        onQuickLook: (@MainActor (ShelfItemID) -> Void)? = nil,
        onRename: (@MainActor (ShelfItemID) -> Void)? = nil,
        onMoveToTrash: (@MainActor (ShelfItemID) -> Void)? = nil,
        onOpenWith: (@MainActor (ShelfItemID, URL) -> Void)? = nil
    ) {
        self.item = item
        self.isSelected = isSelected
        self.metadataText = metadataText
        self.onRemove = onRemove
        self.onBeginDrag = onBeginDrag
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.onQuickLook = onQuickLook
        self.onRename = onRename
        self.onMoveToTrash = onMoveToTrash
        self.onOpenWith = onOpenWith
        super.init(frame: NSRect(x: 0, y: 0, width: 288, height: ShelfAppearance.rowHeight))
        setupUI()
        applyItemState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var mouseDownCanMoveWindow: Bool {
        false
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 44.0)
    }

    /// Reconfigures this row in-place for virtualized `NSTableView` cell reuse (P0-12).
    public func configure(
        item: ShelfItem,
        isSelected: Bool,
        metadataText: String?,
        shelfColor: ShelfColor = .neutral,
        onRemove: @escaping @MainActor (ShelfItemID) -> Void,
        onBeginDrag: @escaping @MainActor (ShelfItemID, NSEvent) -> Void,
        onSelect: (@MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void)? = nil,
        onDoubleClick: (@MainActor (ShelfItemID) -> Void)? = nil,
        onQuickLook: (@MainActor (ShelfItemID) -> Void)? = nil,
        onRename: (@MainActor (ShelfItemID) -> Void)? = nil,
        onMoveToTrash: (@MainActor (ShelfItemID) -> Void)? = nil,
        onOpenWith: (@MainActor (ShelfItemID, URL) -> Void)? = nil
    ) {
        let itemChanged = self.item.id != item.id || self.item.contentKey != item.contentKey
        self.item = item
        self.isSelected = isSelected
        self.metadataText = metadataText
        self.shelfColor = shelfColor
        self.onRemove = onRemove
        self.onBeginDrag = onBeginDrag
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.onQuickLook = onQuickLook
        self.onRename = onRename
        self.onMoveToTrash = onMoveToTrash
        self.onOpenWith = onOpenWith

        if itemChanged {
            cancelPendingThumbnail()
        }
        applyItemState(reloadThumbnail: itemChanged || iconView.image == nil)
    }

    public func updateMetadataText(_ text: String?) {
        metadataText = text
        applySubtitleText()
    }

    public func setSelected(_ selected: Bool) {
        guard isSelected != selected else { return }
        isSelected = selected
        updateAppearanceColors()
    }

    public func cancelPendingThumbnail() {
        if let token = thumbnailToken {
            ThumbnailCache.shared.cancelRequest(token)
            thumbnailToken = nil
        }
    }

    public func prepareForClose() {
        cancelPendingThumbnail()
        onSelect = nil
        onDoubleClick = nil
        onQuickLook = nil
        onRename = nil
        onMoveToTrash = nil
        onOpenWith = nil
    }

    // MARK: - Context Menu (P2-08)

    override public func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()

        switch item.payload {
        case .file(let filePayload):
            let exists = ShelfStore.fileEntryExists(atPath: filePayload.url.path)

            let openItem = NSMenuItem(title: "Open", action: #selector(handleOpenItem), keyEquivalent: "")
            openItem.target = self
            openItem.isEnabled = exists
            menu.addItem(openItem)

            if exists {
                let openWithItem = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                let apps = OpenWithResolver.commonApplications(for: [filePayload.url])
                if apps.isEmpty {
                    let none = NSMenuItem(title: "No Compatible Applications", action: nil, keyEquivalent: "")
                    none.isEnabled = false
                    sub.addItem(none)
                } else {
                    for app in apps {
                        let title = app.isDefault ? "\(app.displayName) (Default)" : app.displayName
                        let appItem = NSMenuItem(title: title, action: #selector(handleOpenWithApp(_:)), keyEquivalent: "")
                        appItem.target = self
                        appItem.representedObject = app.bundleURL
                        if !isHeadless {
                            let icon = NSWorkspace.shared.icon(forFile: app.bundleURL.path)
                            icon.size = NSSize(width: 16, height: 16)
                            appItem.image = icon
                        }
                        sub.addItem(appItem)
                    }
                }
                openWithItem.submenu = sub
                menu.addItem(openWithItem)
            }

            let qlItem = NSMenuItem(title: "Quick Look", action: #selector(handleQuickLookTapped), keyEquivalent: "")
            qlItem.target = self
            qlItem.isEnabled = exists
            menu.addItem(qlItem)

            menu.addItem(.separator())

            let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(handleRevealInFinder), keyEquivalent: "")
            revealItem.target = self
            revealItem.isEnabled = exists
            menu.addItem(revealItem)

            let copyPathItem = NSMenuItem(title: "Copy Path", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyPathItem.target = self
            menu.addItem(copyPathItem)

            let copyEscapedPathItem = NSMenuItem(title: "Copy Shell-Escaped Path", action: #selector(handleCopyShellEscapedPath), keyEquivalent: "")
            copyEscapedPathItem.target = self
            copyEscapedPathItem.isAlternate = true
            copyEscapedPathItem.keyEquivalentModifierMask = .option
            menu.addItem(copyEscapedPathItem)

            if exists, onRename != nil {
                let renameItem = NSMenuItem(title: "Rename…", action: #selector(handleRenameTapped), keyEquivalent: "")
                renameItem.target = self
                menu.addItem(renameItem)
            }

        case .url:
            let openItem = NSMenuItem(title: "Open Link", action: #selector(handleOpenItem), keyEquivalent: "")
            openItem.target = self
            menu.addItem(openItem)

            let qlItem = NSMenuItem(title: "Quick Look", action: #selector(handleQuickLookTapped), keyEquivalent: "")
            qlItem.target = self
            menu.addItem(qlItem)

            let copyURLItem = NSMenuItem(title: "Copy URL", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyURLItem.target = self
            menu.addItem(copyURLItem)

        case .text:
            let qlItem = NSMenuItem(title: "Quick Look", action: #selector(handleQuickLookTapped), keyEquivalent: "")
            qlItem.target = self
            menu.addItem(qlItem)

            let copyTextItem = NSMenuItem(title: "Copy Text", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyTextItem.target = self
            menu.addItem(copyTextItem)

        case .image:
            let qlItem = NSMenuItem(title: "Quick Look", action: #selector(handleQuickLookTapped), keyEquivalent: "")
            qlItem.target = self
            menu.addItem(qlItem)

            let copyImageItem = NSMenuItem(title: "Copy Image", action: #selector(handleCopyPrimaryValue), keyEquivalent: "")
            copyImageItem.target = self
            menu.addItem(copyImageItem)
        }

        menu.addItem(.separator())
        let removeMenuItem = NSMenuItem(title: "Remove from Shelf", action: #selector(handleRemoveTapped), keyEquivalent: "")
        removeMenuItem.target = self
        menu.addItem(removeMenuItem)

        if case .file = item.payload, onMoveToTrash != nil {
            let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(handleMoveToTrashTapped), keyEquivalent: "")
            trashItem.target = self
            menu.addItem(trashItem)
        }

        return menu
    }

    // MARK: - Tracking, Appearance & Mouse Handling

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

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override public func layout() {
        super.layout()
        updateAppearanceColors()
    }

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateHoverButtons()
        updateAppearanceColors()
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateHoverButtons()
        updateAppearanceColors()
    }

    override public func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if removeButton.frame.contains(localPoint) || (!quickLookButton.isHidden && quickLookButton.frame.contains(localPoint)) {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount == 2 {
            mouseDownPoint = nil
            didStartDragForCurrentPress = false
            onDoubleClick?(item.id)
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
        let localPoint = convert(event.locationInWindow, from: nil)
        let shouldSelect = !didStartDragForCurrentPress && mouseDownPoint != nil && bounds.contains(localPoint)
        mouseDownPoint = nil
        didStartDragForCurrentPress = false
        if shouldSelect {
            onSelect?(item.id, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        }
        super.mouseUp(with: event)
    }

    // MARK: - Setup & Configuration

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = ShelfAppearance.rowCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 6.0
        iconView.layer?.masksToBounds = true

        configurePassThroughLabel(titleLabel)
        titleLabel.font = ShelfAppearance.itemTitleFont
        titleLabel.textColor = ShelfAppearance.primaryTextColor
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configurePassThroughLabel(subtitleLabel)
        subtitleLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .regular)
        subtitleLabel.textColor = ShelfAppearance.secondaryTextColor
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        configurePassThroughLabel(kindBadge)
        kindBadge.font = ShelfAppearance.badgeFont
        kindBadge.alignment = .center
        kindBadge.wantsLayer = true
        kindBadge.layer?.cornerRadius = 4.0
        kindBadge.layer?.masksToBounds = true
        kindBadge.setContentHuggingPriority(.required, for: .horizontal)

        quickLookButton.translatesAutoresizingMaskIntoConstraints = false
        quickLookButton.bezelStyle = .inline
        quickLookButton.isBordered = false
        quickLookButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Quick Look")
        quickLookButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        quickLookButton.contentTintColor = .secondaryLabelColor
        quickLookButton.toolTip = "Quick Look (Space)"
        quickLookButton.setAccessibilityLabel("Quick Look")
        quickLookButton.target = self
        quickLookButton.action = #selector(handleQuickLookTapped)
        quickLookButton.isHidden = true

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.bezelStyle = .inline
        removeButton.isBordered = false
        removeButton.title = "×"
        removeButton.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        removeButton.contentTintColor = .secondaryLabelColor
        removeButton.toolTip = "Remove from shelf"
        removeButton.target = self
        removeButton.action = #selector(handleRemoveTapped)
        removeButton.setContentHuggingPriority(.required, for: .horizontal)

        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.5
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(subtitleLabel)

        addSubview(iconView)
        addSubview(textStack)
        addSubview(kindBadge)
        addSubview(quickLookButton)
        addSubview(removeButton)

        quickLookWidthConstraint = quickLookButton.widthAnchor.constraint(equalToConstant: 0)
        quickLookTrailingConstraint = quickLookButton.trailingAnchor.constraint(equalTo: removeButton.leadingAnchor, constant: 0)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),

            textStack.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: kindBadge.leadingAnchor, constant: -6),

            kindBadge.centerYAnchor.constraint(equalTo: centerYAnchor),
            kindBadge.trailingAnchor.constraint(equalTo: quickLookButton.leadingAnchor, constant: -4),
            kindBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 32),

            quickLookButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            quickLookTrailingConstraint,
            quickLookWidthConstraint,
            quickLookButton.heightAnchor.constraint(equalToConstant: 20),

            removeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            removeButton.widthAnchor.constraint(equalToConstant: 22),
            removeButton.heightAnchor.constraint(equalToConstant: 22)
        ])

        updateAppearanceColors()
    }

    private func configurePassThroughLabel(_ label: PassThroughTextField) {
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isEditable = false
        label.isSelectable = false
        label.isBezeled = false
        label.isBordered = false
        label.drawsBackground = false
    }

    private func applyItemState(reloadThumbnail: Bool = true) {
        titleLabel.stringValue = item.title
        // P2-05: Middle truncation keeps extensions visible for files/images; tail truncation for text/URLs
        switch item.payload {
        case .file, .image:
            titleLabel.lineBreakMode = .byTruncatingMiddle
            subtitleLabel.lineBreakMode = .byTruncatingMiddle
        case .text, .url:
            titleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.lineBreakMode = .byTruncatingTail
        }

        applySubtitleText()

        let badgeText: String
        switch item.payload {
        case .file(let filePayload):
            if filePayload.isPackage {
                badgeText = filePayload.url.pathExtension.lowercased() == "app" ? "APP" : "PKG"
            } else if filePayload.isDirectory {
                badgeText = "DIR"
            } else if item.isPDFFile {
                badgeText = "PDF"
            } else if item.isImageFile {
                badgeText = "IMG"
            } else {
                badgeText = "FILE"
            }
        case .text:
            badgeText = "TXT"
        case .image:
            badgeText = "IMG"
        case .url:
            badgeText = "URL"
        }

        kindBadge.stringValue = " \(badgeText) "
        removeButton.setAccessibilityLabel("Remove \(item.title)")
        quickLookButton.setAccessibilityLabel("Quick Look \(item.title)")
        setAccessibilityRole(.row)
        setAccessibilityLabel("\(item.title), \(subtitleLabel.stringValue)")

        if reloadThumbnail {
            loadThumbnailAsync()
        }

        updateHoverButtons()
        updateAppearanceColors()
    }

    private func applySubtitleText() {
        switch item.availability {
        case .available:
            subtitleLabel.stringValue = metadataText ?? item.subtitle
            subtitleLabel.textColor = ShelfAppearance.secondaryTextColor
        case .missing(let reason):
            subtitleLabel.stringValue = "Missing: \(reason)"
            subtitleLabel.textColor = .systemRed
        }
    }

    private func loadThumbnailAsync() {
        cancelPendingThumbnail()

        if isHeadless {
            iconView.image = ThumbnailCache.shared.synchronousPreview(
                for: item,
                size: CGSize(width: 28, height: 28),
                scale: 2.0
            )
            iconView.contentTintColor = nil
            return
        }

        // Immediate lightweight SF Symbol placeholder (zero blocking disk/image decode on main thread — P0-12!)
        let symbolName = ShelfAppearance.symbolName(for: item)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: item.title)
        iconView.contentTintColor = ShelfAppearance.accentColor(for: item.kind)

        let expectedItemID = item.id
        thumbnailToken = ThumbnailCache.shared.requestThumbnail(
            for: item,
            size: CGSize(width: 28, height: 28),
            scale: 2.0
        ) { [weak self] image in
            guard let self, self.item.id == expectedItemID else { return }
            self.iconView.image = image
            self.iconView.contentTintColor = nil
        }
    }

    private func updateHoverButtons() {
        let showQuickLook = isHovered && onQuickLook != nil
        quickLookButton.isHidden = !showQuickLook
        quickLookWidthConstraint.constant = showQuickLook ? 20 : 0
        quickLookTrailingConstraint.constant = showQuickLook ? -2 : 0
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = ShelfAppearance.isDarkAppearance(effectiveAppearance)
            let accent = ShelfColorPalette.accentColor(for: shelfColor)
            let kindAccent = ShelfAppearance.accentColor(for: item.kind)

            if isSelected {
                layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
                layer?.borderWidth = 1.5
                layer?.borderColor = accent.withAlphaComponent(0.75).cgColor
            } else {
                let bgColor = isHovered ? ShelfAppearance.rowHoverBackgroundColor : ShelfAppearance.rowBackgroundColor
                layer?.backgroundColor = bgColor.cgColor
                layer?.borderWidth = 0.0
                layer?.borderColor = nil
            }

            let resolvedKindAccent = ShelfColorPalette.resolve(kindAccent, in: effectiveAppearance)
            kindBadge.textColor = isDark
                ? (resolvedKindAccent.blended(withFraction: 0.42, of: .white) ?? .white)
                : resolvedKindAccent
            kindBadge.layer?.backgroundColor = resolvedKindAccent.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor
        }
    }

    // MARK: - Actions (P2-08)

    @objc private func handleOpenItem() {
        onDoubleClick?(item.id)
    }

    @objc private func handleOpenWithApp(_ sender: NSMenuItem) {
        guard let appURL = sender.representedObject as? URL else { return }
        onOpenWith?(item.id, appURL)
    }

    @objc private func handleQuickLookTapped() {
        onQuickLook?(item.id)
    }

    @objc private func handleRevealInFinder() {
        guard !isHeadless else { return }
        if case .file(let filePayload) = item.payload {
            NSWorkspace.shared.activateFileViewerSelecting([filePayload.url])
        }
    }

    @objc private func handleCopyPrimaryValue() {
        guard !isHeadless else { return }
        Self.writeItemToPasteboard(item, pasteboard: .general, shellEscapePaths: false, copyFileObject: false)
    }

    @objc private func handleCopyShellEscapedPath() {
        guard !isHeadless else { return }
        Self.writeItemToPasteboard(item, pasteboard: .general, shellEscapePaths: true, copyFileObject: false)
    }

    /// Writes rich, format-complete representations to `pasteboard` (P2-08):
    /// - `.text`: `.rtf` + `.string`
    /// - `.image`: `.png` + `.tiff`
    /// - `.file`: real `NSURL` (when `copyFileObject == true`) or POSIX/shell-escaped path string
    /// - `.url`: `.URL` + `.string`
    public static func writeItemToPasteboard(
        _ item: ShelfItem,
        pasteboard: NSPasteboard,
        shellEscapePaths: Bool = false,
        copyFileObject: Bool = false
    ) {
        pasteboard.clearContents()
        switch item.payload {
        case .file(let filePayload):
            if copyFileObject {
                let fileURL = URL(fileURLWithPath: filePayload.url.path, isDirectory: filePayload.isDirectory)
                pasteboard.writeObjects([fileURL as NSURL])
            } else {
                let path = filePayload.url.path
                let formatted = shellEscapePaths ? shellEscaped(path) : path
                pasteboard.setString(formatted, forType: .string)
            }

        case .url(let urlPayload):
            let pbItem = NSPasteboardItem()
            let absolute = urlPayload.url.absoluteString
            pbItem.setString(absolute, forType: .URL)
            pbItem.setString(absolute, forType: .string)
            if let title = urlPayload.title, !title.isEmpty {
                pbItem.setString(title, forType: NSPasteboard.PasteboardType("public.url-name"))
            }
            pasteboard.writeObjects([pbItem])

        case .text(let textPayload):
            let pbItem = NSPasteboardItem()
            if let rtfData = textPayload.rtfData {
                pbItem.setData(rtfData, forType: .rtf)
            }
            pbItem.setString(textPayload.plainText, forType: .string)
            pasteboard.writeObjects([pbItem])

        case .image(let imagePayload):
            let pbItem = NSPasteboardItem()
            pbItem.setData(imagePayload.pngData, forType: .png)
            if let tiffData = NSImage(data: imagePayload.pngData)?.tiffRepresentation {
                pbItem.setData(tiffData, forType: .tiff)
            }
            pasteboard.writeObjects([pbItem])
        }
    }

    public static func shellEscaped(_ path: String) -> String {
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    @objc private func handleRenameTapped() {
        onRename?(item.id)
    }

    @objc private func handleRemoveTapped() {
        onRemove(item.id)
    }

    @objc private func handleMoveToTrashTapped() {
        onMoveToTrash?(item.id)
    }
}
