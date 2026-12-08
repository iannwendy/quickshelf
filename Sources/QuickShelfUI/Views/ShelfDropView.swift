import AppKit
import QuickShelfCore

@MainActor
public final class ShelfDropView: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    public let store: ShelfStore
    public var shelfID: ShelfID { store.id }
    public private(set) var isDropTargeted: Bool = false
    public private(set) var lastValidationError: String?
    public private(set) var lastPreparedDragOutItemIDs: [ShelfItemID] = []
    public var onDragEntered: (() -> Void)?
    public var onDragExited: (() -> Void)?
    public var dragSessionStarter: ((_ items: [NSDraggingItem], _ event: NSEvent, _ source: any NSDraggingSource) -> NSDraggingSession?)?
    internal var onItemsChanged: (() -> Void)?

    private var isHeadless: Bool {
        store.configuration.isHeadlessTesting
            || NSApplication.shared.activationPolicy() == .prohibited
            || ProcessInfo.processInfo.environment["QUICKSHELF_HEADLESS_TEST"] == "1"
    }

    private static let filenamesPboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let webURLsWithTitlesType = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")

    private static let supportedContentTypes: [NSPasteboard.PasteboardType] = [
        .fileURL,
        .URL,
        .png,
        .tiff,
        .rtf,
        .string,
        filenamesPboardType,
        webURLsWithTitlesType
    ]

    private static let allRegisteredTypes: [NSPasteboard.PasteboardType] =
        supportedContentTypes + [PasteboardReadOptions.internalSourceShelfType]

    private let backdropView = NSVisualEffectView()
    private let highlightOverlay = NonHitTestingView()
    private let headerTitleLabel = NSTextField(labelWithString: "QuickShelf")
    private let countBadgeLabel = NSTextField(labelWithString: "0")
    private let closeButton = NSButton()

    private let errorBanner = NSView()
    private let errorLabel = NSTextField(labelWithString: "")

    private let emptyStateContainer = NSView()
    private let emptyIconView = NSImageView()
    private let emptyTitleLabel = NSTextField(labelWithString: "Drop items here")
    private let emptySubtitleLabel = NSTextField(labelWithString: "Files, folders, text, images, or links")

    private let scrollView = NSScrollView()
    private let stackView = NSStackView()

    private let dragAllButton = DragAllButton()
    private let clearButton = NSButton()

    private var activeDragSessions: [ObjectIdentifier: [ShelfItemID]] = [:]
    private var activeDragSessionOrder: [ObjectIdentifier] = []

    public init(store: ShelfStore, frame: NSRect = .zero) {
        self.store = store
        super.init(frame: frame)
        setupUI()
        registerForDraggedTypes(Self.allRegisteredTypes)
        refreshItems()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func layout() {
        super.layout()
        updateVisualBorders()
    }

    public func refreshItems() {
        let items = store.items
        countBadgeLabel.stringValue = "\(items.count)"
        dragAllButton.isEnabled = !items.isEmpty
        clearButton.isEnabled = !items.isEmpty

        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }

        for item in items {
            let row = ShelfItemRowView(
                item: item,
                onRemove: { [weak self] itemID in
                    guard let self else { return }
                    _ = self.store.removeItem(id: itemID)
                    self.refreshItems()
                    self.onItemsChanged?()
                },
                onBeginDrag: { [weak self] itemID, event in
                    self?.beginDragOut(for: [itemID], event: event)
                }
            )
            stackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
        }

        let isEmpty = items.isEmpty
        emptyStateContainer.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
    }

    public func showValidationError(_ message: String) {
        lastValidationError = message
        errorLabel.stringValue = message
        errorBanner.isHidden = false
    }

    public func clearValidationError() {
        lastValidationError = nil
        errorLabel.stringValue = ""
        errorBanner.isHidden = true
    }

    @discardableResult
    public func pasteFromGeneralPasteboard() -> Bool {
        paste(from: NSPasteboard.general)
    }

    @discardableResult
    public func paste(from pasteboard: NSPasteboard) -> Bool {
        let payloads = PasteboardCodec.readPayloads(from: pasteboard)
        guard !payloads.isEmpty else {
            return false
        }
        clearValidationError()
        _ = store.append(payloads: payloads)
        refreshItems()
        onItemsChanged?()
        return true
    }

    internal func prepareForClose() {
        onDragEntered = nil
        onDragExited = nil
        onItemsChanged = nil
        dragSessionStarter = nil
        activeDragSessions.removeAll()
        activeDragSessionOrder.removeAll()
        for view in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        backdropView.state = .inactive
        backdropView.removeFromSuperview()
        unregisterDraggedTypes()
    }

    public func allowedOperationMask(for context: NSDraggingContext) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            return [.copy, .generic]
        case .withinApplication:
            return [.copy, .move]
        @unknown default:
            return [.copy]
        }
    }

    public func handleDragOutCompletion(for itemIDs: [ShelfItemID], operation: NSDragOperation) {
        guard !operation.isEmpty else {
            // Cancelled drag: keep shelf items and original files completely intact.
            return
        }

        if store.configuration.autoRemoveOnSuccessfulDragOut, !itemIDs.isEmpty {
            store.removeItems(ids: itemIDs)
            refreshItems()
            onItemsChanged?()
        }
    }

    @discardableResult
    public func beginDragOut(for itemIDs: [ShelfItemID], event: NSEvent) -> NSDraggingSession? {
        let selectedItems = itemIDs.compactMap { id in
            store.items.first(where: { $0.id == id })
        }
        guard !selectedItems.isEmpty else {
            return nil
        }

        let result = DragPayloadBuilder.prepareDragOut(
            items: selectedItems,
            sourceShelfID: store.id,
            promiseDelegate: self
        )

        switch result {
        case .missingFiles(let missingIDs, let missingURLs):
            for missingID in missingIDs {
                store.markItemMissing(id: missingID, reason: "File not found on disk")
            }
            let firstName = missingURLs.first?.lastPathComponent ?? "File"
            let message = missingURLs.count > 1
                ? "Missing \(missingURLs.count) files (e.g. \(firstName))"
                : "Missing file: \(firstName)"
            showValidationError(message)
            refreshItems()
            return nil

        case .ready(let writers, let draggedIDs):
            clearValidationError()
            lastPreparedDragOutItemIDs = draggedIDs
            var draggingItems: [NSDraggingItem] = []
            draggingItems.reserveCapacity(writers.count)

            let localPoint = convert(event.locationInWindow, from: nil)
            let previewImage = NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: "Dragged Item")
                ?? NSImage(size: NSSize(width: 32, height: 32))
            previewImage.size = NSSize(width: 32, height: 32)

            for (index, writer) in writers.enumerated() {
                let dragItem = NSDraggingItem(pasteboardWriter: writer)
                let offset = CGFloat(index) * 4.0
                let dragRect = NSRect(
                    x: localPoint.x - 16 + offset,
                    y: localPoint.y - 16 - offset,
                    width: 32,
                    height: 32
                )
                dragItem.setDraggingFrame(dragRect, contents: previewImage)
                draggingItems.append(dragItem)
            }

            let session: NSDraggingSession
            if let starter = dragSessionStarter {
                guard let customSession = starter(draggingItems, event, self),
                      unsafeBitCast(customSession, to: UInt.self) != 0 else {
                    return nil
                }
                session = customSession
            } else if isHeadless {
                return nil
            } else {
                guard window != nil else {
                    return nil
                }
                let appKitSession = beginDraggingSession(with: draggingItems, event: event, source: self)
                guard unsafeBitCast(appKitSession, to: UInt.self) != 0 else {
                    return nil
                }
                appKitSession.draggingFormation = draggingItems.count > 1 ? .pile : .default
                session = appKitSession
            }

            let sessionKey = ObjectIdentifier(session)
            if activeDragSessions[sessionKey] == nil {
                activeDragSessionOrder.append(sessionKey)
                if activeDragSessionOrder.count > 16 {
                    let evicted = activeDragSessionOrder.removeFirst()
                    activeDragSessions.removeValue(forKey: evicted)
                }
            }
            activeDragSessions[sessionKey] = draggedIDs
            return session
        }
    }

    // MARK: - NSDraggingDestination

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isSelfDrop(sender), canAcceptDrag(sender) else {
            isDropTargeted = false
            updateVisualBorders()
            return []
        }

        isDropTargeted = true
        updateVisualBorders()
        onDragEntered?()
        return .copy
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isSelfDrop(sender), canAcceptDrag(sender) else {
            return []
        }
        return .copy
    }

    override public func draggingExited(_ sender: (any NSDraggingInfo)?) {
        isDropTargeted = false
        updateVisualBorders()
        onDragExited?()
    }

    override public func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !isSelfDrop(sender) && canAcceptDrag(sender)
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isDropTargeted = false
        updateVisualBorders()

        guard !isSelfDrop(sender) else {
            return false
        }

        let payloads = PasteboardCodec.readPayloads(from: sender.draggingPasteboard)
        guard !payloads.isEmpty else {
            return false
        }

        clearValidationError()
        _ = store.append(payloads: payloads)
        refreshItems()
        onItemsChanged?()
        return true
    }

    // MARK: - NSDraggingSource

    public func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        allowedOperationMask(for: context)
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        let sessionKey = ObjectIdentifier(session)
        let draggedIDs = activeDragSessions.removeValue(forKey: sessionKey) ?? []
        activeDragSessionOrder.removeAll { $0 == sessionKey }
        guard !operation.isEmpty else {
            handleDragOutCompletion(for: [], operation: operation)
            return
        }

        handleDragOutCompletion(for: draggedIDs, operation: operation)
    }

    // MARK: - NSFilePromiseProviderDelegate

    nonisolated public func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        OperationQueue.main
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        let box = UncheckedSendableBox(filePromiseProvider as? QuickShelfImagePromiseProvider)
        if Thread.isMainThread {
            return MainActor.assumeIsolated { box.value?.suggestedFileName ?? "Image.png" }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { box.value?.suggestedFileName ?? "Image.png" }
        }
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        let pngData: Data?
        if let directData = filePromiseProvider.pasteboardPropertyList(forType: .png) as? Data {
            pngData = directData
        } else {
            let box = UncheckedSendableBox(filePromiseProvider as? QuickShelfImagePromiseProvider)
            if Thread.isMainThread {
                pngData = MainActor.assumeIsolated { box.value?.pngData }
            } else {
                pngData = DispatchQueue.main.sync {
                    MainActor.assumeIsolated { box.value?.pngData }
                }
            }
        }
        guard let pngData else {
            completionHandler(nil)
            return
        }
        do {
            try pngData.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    // MARK: - Helpers

    private func isSelfDrop(_ sender: any NSDraggingInfo) -> Bool {
        if let sourceView = sender.draggingSource as? ShelfDropView, sourceView.shelfID == store.id {
            return true
        }
        if PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard) == store.id {
            return true
        }
        return false
    }

    private func canAcceptDrag(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.availableType(from: Self.supportedContentTypes) != nil
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = ShelfAppearance.cornerRadius
        layer?.masksToBounds = true

        backdropView.translatesAutoresizingMaskIntoConstraints = false
        backdropView.material = .hudWindow
        backdropView.blendingMode = .behindWindow
        backdropView.state = .active
        backdropView.wantsLayer = true
        backdropView.layer?.cornerRadius = ShelfAppearance.cornerRadius
        backdropView.layer?.masksToBounds = true
        addSubview(backdropView)

        highlightOverlay.translatesAutoresizingMaskIntoConstraints = false
        highlightOverlay.wantsLayer = true
        highlightOverlay.layer?.cornerRadius = ShelfAppearance.cornerRadius - 2
        highlightOverlay.layer?.borderWidth = 1.5
        backdropView.addSubview(highlightOverlay)

        // Header
        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerTitleLabel.font = ShelfAppearance.titleFont
        headerTitleLabel.textColor = ShelfAppearance.primaryTextColor

        countBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        countBadgeLabel.font = ShelfAppearance.badgeFont
        countBadgeLabel.textColor = .secondaryLabelColor
        countBadgeLabel.alignment = .center
        countBadgeLabel.wantsLayer = true
        countBadgeLabel.layer?.cornerRadius = 6.0
        countBadgeLabel.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.title = "Close"
        closeButton.target = self
        closeButton.action = #selector(handleCloseTapped)

        let headerStack = NSStackView(views: [headerTitleLabel, countBadgeLabel, NSView(), closeButton])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 6
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        // Error Banner
        errorBanner.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.wantsLayer = true
        errorBanner.layer?.cornerRadius = 8.0
        errorBanner.layer?.borderWidth = 1.0
        errorBanner.layer?.backgroundColor = ShelfAppearance.errorBannerBackgroundColor.cgColor
        errorBanner.layer?.borderColor = ShelfAppearance.errorBannerBorderColor.cgColor
        errorBanner.isHidden = true

        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = ShelfAppearance.subtitleFont
        errorLabel.textColor = .systemRed
        errorLabel.lineBreakMode = .byTruncatingTail
        errorLabel.maximumNumberOfLines = 2
        errorBanner.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.leadingAnchor.constraint(equalTo: errorBanner.leadingAnchor, constant: 8),
            errorLabel.trailingAnchor.constraint(equalTo: errorBanner.trailingAnchor, constant: -8),
            errorLabel.topAnchor.constraint(equalTo: errorBanner.topAnchor, constant: 5),
            errorLabel.bottomAnchor.constraint(equalTo: errorBanner.bottomAnchor, constant: -5)
        ])

        // Empty State
        emptyStateContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyIconView.translatesAutoresizingMaskIntoConstraints = false
        emptyIconView.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: "Drop zone")
        emptyIconView.contentTintColor = .secondaryLabelColor
        emptyIconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 22, weight: .medium)

        emptyTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyTitleLabel.font = ShelfAppearance.emptyTitleFont
        emptyTitleLabel.textColor = ShelfAppearance.primaryTextColor
        emptyTitleLabel.alignment = .center

        emptySubtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        emptySubtitleLabel.font = ShelfAppearance.emptySubtitleFont
        emptySubtitleLabel.textColor = ShelfAppearance.secondaryTextColor
        emptySubtitleLabel.alignment = .center

        let emptyStack = NSStackView(views: [emptyIconView, emptyTitleLabel, emptySubtitleLabel])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 4
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        emptyStateContainer.addSubview(emptyStack)
        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: emptyStateContainer.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyStateContainer.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyStateContainer.leadingAnchor, constant: 8),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyStateContainer.trailingAnchor, constant: -8)
        ])

        // Scrollable Item List
        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = ShelfAppearance.rowSpacing
        stackView.translatesAutoresizingMaskIntoConstraints = false

        let documentContainer = FlippedContentView()
        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        documentContainer.addSubview(stackView)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.documentView = documentContainer

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: documentContainer.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor),
            stackView.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor),
            documentContainer.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor)
        ])

        let bodyContainer = NSView()
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(emptyStateContainer)
        bodyContainer.addSubview(scrollView)
        NSLayoutConstraint.activate([
            emptyStateContainer.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            emptyStateContainer.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            emptyStateContainer.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            emptyStateContainer.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor)
        ])

        // Footer Actions
        dragAllButton.translatesAutoresizingMaskIntoConstraints = false
        dragAllButton.bezelStyle = .rounded
        dragAllButton.controlSize = .small
        dragAllButton.title = "Drag All"
        dragAllButton.toolTip = "Drag onto Finder or another app to drop all items"
        dragAllButton.onBeginDrag = { [weak self] event in
            guard let self, !self.store.items.isEmpty else { return }
            self.beginDragOut(for: self.store.items.map(\.id), event: event)
        }

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.title = "Clear"
        clearButton.target = self
        clearButton.action = #selector(handleClearTapped)

        let footerStack = NSStackView(views: [dragAllButton, NSView(), clearButton])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 6
        footerStack.translatesAutoresizingMaskIntoConstraints = false

        let mainStack = NSStackView(views: [headerStack, errorBanner, bodyContainer, footerStack])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 8
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        backdropView.addSubview(mainStack)

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            highlightOverlay.topAnchor.constraint(equalTo: backdropView.topAnchor, constant: 2),
            highlightOverlay.leadingAnchor.constraint(equalTo: backdropView.leadingAnchor, constant: 2),
            highlightOverlay.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor, constant: -2),
            highlightOverlay.bottomAnchor.constraint(equalTo: backdropView.bottomAnchor, constant: -2),

            mainStack.topAnchor.constraint(equalTo: backdropView.topAnchor, constant: ShelfAppearance.contentPadding),
            mainStack.leadingAnchor.constraint(equalTo: backdropView.leadingAnchor, constant: ShelfAppearance.contentPadding),
            mainStack.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor, constant: -ShelfAppearance.contentPadding),
            mainStack.bottomAnchor.constraint(equalTo: backdropView.bottomAnchor, constant: -ShelfAppearance.contentPadding),

            headerStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            countBadgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            errorBanner.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            bodyContainer.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            footerStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor)
        ])

        updateVisualBorders()
    }

    private func updateVisualBorders() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isDropTargeted {
                highlightOverlay.layer?.borderColor = ShelfAppearance.dropHighlightColor.cgColor
                highlightOverlay.layer?.backgroundColor = ShelfAppearance.dropHighlightFillColor.cgColor
            } else {
                highlightOverlay.layer?.borderColor = ShelfAppearance.borderColor.cgColor
                highlightOverlay.layer?.backgroundColor = NSColor.clear.cgColor
            }
        }
    }

    @objc private func handleClearTapped() {
        store.clearAll()
        refreshItems()
        onItemsChanged?()
    }

    @objc private func handleCloseTapped() {
        store.requestClose()
    }
}

private final class FlippedContentView: NSView {
    override var isFlipped: Bool { true }
}

private final class NonHitTestingView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) {
        self.value = value
    }
}

@MainActor
private final class DragAllButton: NSButton {
    var onBeginDrag: ((NSEvent) -> Void)?
    var onClick: (() -> Void)?
    private var mouseDownLocation: NSPoint?
    private var didStartDrag = false

    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        mouseDownLocation = convert(event.locationInWindow, from: nil)
        didStartDrag = false
        isHighlighted = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, !didStartDrag, let start = mouseDownLocation else {
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        if hypot(pt.x - start.x, pt.y - start.y) >= 4.0 {
            didStartDrag = true
            isHighlighted = false
            onBeginDrag?(event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let shouldClick = isEnabled && !didStartDrag && mouseDownLocation != nil && bounds.contains(localPoint)
        mouseDownLocation = nil
        didStartDrag = false
        isHighlighted = false
        if shouldClick {
            onClick?()
        }
    }
}
