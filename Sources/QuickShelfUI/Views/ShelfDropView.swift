import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class ShelfDropView: NSView, ShelfDraggingSource, NSDraggingSource, NSFilePromiseProviderDelegate {
    public let store: ShelfStore
    public var shelfID: ShelfID { store.id }
    public var sourceShelfID: ShelfID { store.id }

    public private(set) var isDropTargeted: Bool = false
    public private(set) var lastValidationError: String?
    public private(set) var lastPreparedDragOutItemIDs: [ShelfItemID] = []
    public private(set) var isDetailExpanded: Bool = false
    public private(set) var isReceivingFilePromises: Bool = false

    public var onDragEntered: (() -> Void)?
    public var onDragExited: (() -> Void)?
    public var dragSessionStarter: ((_ items: [NSDraggingItem], _ event: NSEvent, _ source: any NSDraggingSource) -> NSDraggingSession?)?
    public var onRequestToggleDetail: ((_ expand: Bool) -> Void)?
    public var onRequestDock: ((_ edge: ShelfDockEdge) -> Void)?
    public var onRequestNewShelf: (() -> Void)?
    public var onRequestQuickLook: ((_ itemIDs: [ShelfItemID]) -> Void)?
    public var onSettingsLookup: (() -> ShelfSettings)?
    public var onDetailPreferredSizeChanged: (() -> Void)?
    internal var onItemsChanged: (() -> Void)?

    /// Injectable promise cache so tests can isolate temporary directories.
    public var filePromiseCache: FilePromiseCache = .shared

    /// Exposed Dropover subviews (also consumed by `--render-visual-qa` & UI tests).
    public let surfaceView: ShelfSurfaceView
    public let headerView = ShelfCompactHeaderView()
    public let compactStackView = ShelfCompactStackView()
    public let titleButton = ShelfCompactTitleButton()
    public let detailView: ShelfDetailView
    public let toastBanner = ShelfToastBanner()
    public let commandBar = CommandBarPopover()

    public var offscreenPreviewMode: Bool {
        get { surfaceView.offscreenPreviewMode }
        set {
            surfaceView.offscreenPreviewMode = newValue
            toastBanner.offscreenPreviewMode = newValue
            commandBar.surfaceView.offscreenPreviewMode = newValue
        }
    }

    private var isHeadless: Bool {
        HeadlessRuntime.isHeadless(configuration: store.configuration)
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    private static let filenamesPboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let webURLsWithTitlesType = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
    private static let jpegType = NSPasteboard.PasteboardType("public.jpeg")
    private static let heicType = NSPasteboard.PasteboardType("public.heic")
    private static let webpType = NSPasteboard.PasteboardType("org.webmproject.webp")
    private static let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")

    /// All supported drop types including `NSFilePromiseReceiver.readableDraggedTypes` (P0-03).
    public static let supportedContentTypes: [NSPasteboard.PasteboardType] = {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL,
            .URL,
            .png,
            .tiff,
            jpegType,
            heicType,
            webpType,
            gifType,
            .rtf,
            .string,
            filenamesPboardType,
            webURLsWithTitlesType
        ]
        for rawType in NSFilePromiseReceiver.readableDraggedTypes {
            let pbType = NSPasteboard.PasteboardType(rawType)
            if !types.contains(pbType) {
                types.append(pbType)
            }
        }
        return types
    }()

    public static let allRegisteredTypes: [NSPasteboard.PasteboardType] =
        supportedContentTypes + [PasteboardReadOptions.internalSourceShelfType]

    /// Dedicated background queue solely for fallback `NSFilePromiseProviderDelegate` conformance (P0-04).
    nonisolated private static let fallbackPromiseQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.quickshelf.dropview-fallback-promise"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private var activeDragSessions: [ObjectIdentifier: [ShelfItemID]] = [:]
    private var activeDragSessionOrder: [ObjectIdentifier] = []
    private var actionTasks: [UUID: Task<Void, Never>] = [:]
    private var isClosed: Bool = false

    public init(store: ShelfStore, frame: NSRect = NSRect(origin: .zero, size: ShelfAppearance.compactSize)) {
        self.store = store
        self.surfaceView = ShelfSurfaceView(cornerRadius: ShelfAppearance.compactCornerRadius, shelfColor: store.color)
        self.detailView = ShelfDetailView(shelfID: store.id, layoutMode: .grid)
        super.init(frame: frame)
        setupUI()
        wireSubviewCallbacks()
        registerForDraggedTypes(Self.allRegisteredTypes)
        refreshItems(animateDropIn: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var mouseDownCanMoveWindow: Bool {
        false
    }

    override public func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            let local = convert(event.locationInWindow, from: nil)
            let edgeHitMargin: CGFloat = 14.0
            if local.x <= edgeHitMargin {
                onRequestDock?(.left)
                return
            }
            if local.x >= bounds.maxX - edgeHitMargin {
                onRequestDock?(.right)
                return
            }
        }
        super.mouseDown(with: event)
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceView.refreshAppearance()
        headerView.updateVisualState()
    }

    // MARK: - Public State & Refresh

    public func refreshItems() {
        refreshItems(animateDropIn: false)
    }

    public func refreshItems(animateDropIn: Bool) {
        // P0-12: NEVER mutate or rebuild subviews after the shelf has closed!
        guard !isClosed, store.state != .closing else { return }

        let items = store.items
        let color = store.color
        let settings = currentSettings()

        surfaceView.shelfColor = color
        headerView.shelfColor = color
        headerView.isPinned = store.isPinned
        headerView.isEmpty = items.isEmpty
        headerView.updateVisualState()

        compactStackView.shelfColor = color
        compactStackView.update(items: items, animateDropIn: animateDropIn)

        detailView.shelfColor = color
        detailView.showItemMetadata = settings.showItemMetadata
        if isDetailExpanded {
            detailView.reload(items: items)
        }

        titleButton.showsExpandChevron = !items.isEmpty
        titleButton.titleText = (items.isEmpty && store.customName == nil) ? "Empty Shelf" : store.displayTitle
        titleButton.tooltipText = makeTitleTooltip(for: items)
        titleButton.isExpanded = isDetailExpanded
    }

    public func setDetailExpanded(_ expanded: Bool) {
        guard !isClosed, store.state != .closing else { return }
        guard isDetailExpanded != expanded else { return }
        isDetailExpanded = expanded

        if expanded {
            let preferredLayout = currentSettings().defaultDetailLayout
            if detailView.allItems.isEmpty {
                detailView.layoutMode = preferredLayout
            }
            detailView.reload(items: store.items)
        } else {
            detailView.cancelInlineRename()
        }

        compactStackView.isHidden = expanded
        detailView.isHidden = !expanded
        surfaceView.cornerRadius = expanded ? ShelfAppearance.detailCornerRadius : ShelfAppearance.compactCornerRadius
        titleButton.isExpanded = expanded
    }

    public func setKeyWindowActive(_ active: Bool) {
        guard !isClosed else { return }
        headerView.isKeyWindowActive = active
    }

    public func setOptionKeyHeld(_ held: Bool) {
        guard !isClosed else { return }
        headerView.isOptionKeyHeld = held
    }

    public func beginShelfRename() {
        guard !isClosed else { return }
        let current = store.customName ?? store.displayTitle
        titleButton.beginInlineRename(currentName: current)
    }

    public func showValidationError(_ message: String) {
        guard !isClosed, store.state != .closing else { return }
        lastValidationError = message
        toastBanner.show(
            message: message,
            symbolName: "exclamationmark.triangle.fill",
            actionTitle: nil,
            duration: 3.5,
            onAction: nil
        )
    }

    public func clearValidationError() {
        lastValidationError = nil
    }

    public func showToast(
        message: String,
        symbolName: String = "checkmark.circle.fill",
        actionTitle: String? = nil,
        duration: TimeInterval = 3.5,
        onAction: (() -> Void)? = nil
    ) {
        guard !isClosed, store.state != .closing else { return }
        toastBanner.show(
            message: message,
            symbolName: symbolName,
            actionTitle: actionTitle,
            duration: duration,
            onAction: onAction
        )
    }

    @discardableResult
    public func pasteFromGeneralPasteboard() -> Bool {
        paste(from: NSPasteboard.general)
    }

    @discardableResult
    public func paste(from pasteboard: NSPasteboard) -> Bool {
        guard !isClosed, store.state != .closing else { return false }
        let payloads = PasteboardCodec.readPayloads(from: pasteboard)
        guard !payloads.isEmpty else {
            return false
        }
        clearValidationError()
        let inserted = store.append(payloads: payloads)
        if inserted.isEmpty {
            showToast(message: "Already on shelf", symbolName: "info.circle.fill", duration: 2.0)
        } else {
            ShelfFeedback.perform(.itemDropped)
            refreshItems(animateDropIn: true)
            onItemsChanged?()
        }
        return true
    }

    @discardableResult
    public func copyActiveItemsToPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard !isClosed else { return false }
        let targets = activeTargetItems()
        guard !targets.isEmpty else { return false }

        // P0-14: Never clobber the user's live general pasteboard during headless tests,
        // while still allowing tests to pass an isolated `NSPasteboard.withUniqueName()`.
        let shouldWritePasteboard = !(isHeadless && pasteboard === NSPasteboard.general)

        if targets.count == 1 {
            if shouldWritePasteboard {
                ShelfItemRowView.writeItemToPasteboard(
                    targets[0],
                    pasteboard: pasteboard,
                    shellEscapePaths: false,
                    copyFileObject: true
                )
            }
        } else {
            let prep = DragPayloadBuilder.prepareDragOut(
                items: targets,
                sourceShelfID: store.id,
                promiseDelegate: nil,
                materializeVirtualFilesDirectory: Self.virtualDragTempDirectory()
            )
            switch prep {
            case .ready(let writers, _):
                if shouldWritePasteboard {
                    pasteboard.clearContents()
                    pasteboard.writeObjects(writers)
                }
            case .missingFiles:
                return false
            }
        }
        showToast(
            message: targets.count == 1 ? "Copied \(targets[0].title)" : "Copied \(targets.count) items",
            symbolName: "doc.on.clipboard.fill",
            duration: 2.2
        )
        return true
    }

    /// Returns selected items when expanded with an active selection, otherwise all items on the shelf.
    public func activeTargetItems() -> [ShelfItem] {
        if isDetailExpanded, !detailView.selectedItemIDs.isEmpty {
            return detailView.activeTargetItems()
        }
        return store.items
    }

    internal func prepareForClose() {
        guard !isClosed else { return }
        isClosed = true

        for (_, task) in actionTasks {
            task.cancel()
        }
        actionTasks.removeAll()

        compactStackView.cancelPendingThumbnails()
        titleButton.stopMarquee()
        titleButton.cancelInlineRename()
        detailView.prepareForClose()
        toastBanner.teardown()
        commandBar.teardown()
        surfaceView.teardown()

        headerView.onCloseOrClear = nil
        headerView.onTogglePin = nil
        headerView.onOpenMoreMenu = nil
        headerView.onContextMenuRequested = nil
        compactStackView.onBeginDragAll = nil
        compactStackView.onDoubleClickTopItem = nil
        titleButton.onToggleExpand = nil
        titleButton.onCommitRename = nil
        titleButton.onContextMenuRequested = nil

        onDragEntered = nil
        onDragExited = nil
        onItemsChanged = nil
        dragSessionStarter = nil
        onRequestToggleDetail = nil
        onRequestDock = nil
        onRequestNewShelf = nil
        onRequestQuickLook = nil
        onSettingsLookup = nil
        onDetailPreferredSizeChanged = nil

        activeDragSessions.removeAll()
        activeDragSessionOrder.removeAll()
        unregisterDraggedTypes()
    }

    // MARK: - Drag-Out Semantics (P0-04, P0-06)

    public func allowedOperationMask(for context: NSDraggingContext) -> NSDragOperation {
        allowedOperationMask(for: context, items: store.items)
    }

    public func allowedOperationMask(for context: NSDraggingContext, items: [ShelfItem]) -> NSDragOperation {
        switch context {
        case .outsideApplication:
            let alwaysCopy = store.configuration.alwaysCopyFiles
                || (onSettingsLookup?().alwaysCopyFiles ?? false)
            let hasFileItem = items.contains {
                if case .file = $0.payload { return true }
                return false
            }
            // Only offer `.move` to external apps when dragging real disk files and `alwaysCopyFiles` is off.
            // Virtual-only payloads (text/URL/image) have no disk source to move.
            if alwaysCopy || (!items.isEmpty && !hasFileItem) {
                return [.copy, .generic]
            }
            return [.copy, .move, .generic]
        case .withinApplication:
            return [.copy, .move]
        @unknown default:
            return [.copy]
        }
    }

    public func handleDragOutCompletion(
        for itemIDs: [ShelfItemID],
        operation: NSDragOperation,
        shiftHeld: Bool = false
    ) {
        guard !isClosed, store.state != .closing else { return }
        guard !operation.isEmpty else {
            // Cancelled drag: keep shelf items and original files completely intact.
            return
        }

        let keepOpenViaSetting = store.configuration.keepShelfOpenAfterDrag
            || (onSettingsLookup?().keepShelfOpenAfterDrag ?? false)
            || !store.configuration.autoRemoveOnSuccessfulDragOut

        // P0-06: Holding Shift or enabling "Keep shelf open after drag" keeps items & shelf open.
        if shiftHeld || keepOpenViaSetting {
            if operation.contains(.move) {
                // Revalidate disk presence so moved-away files do not remain as stale ghosts.
                _ = store.revalidateFiles(removeMissing: false)
                if !isClosed, store.state != .closing {
                    refreshItems(animateDropIn: false)
                    onItemsChanged?()
                }
            }
            return
        }

        guard !itemIDs.isEmpty else { return }
        store.removeItems(ids: itemIDs)
        // P0-12: Removing the last item on an unpinned shelf triggers closeImmediately() -> prepareForClose()!
        guard !isClosed, store.state != .closing else { return }
        refreshItems(animateDropIn: false)
        onItemsChanged?()
    }

    @discardableResult
    public func beginDragOut(for itemIDs: [ShelfItemID], event: NSEvent) -> NSDraggingSession? {
        guard !isClosed, store.state != .closing else { return nil }

        let selectedItems = itemIDs.compactMap { id in
            store.items.first(where: { $0.id == id })
        }
        guard !selectedItems.isEmpty else {
            return nil
        }

        // P0-04: NEVER pass `self` as promiseDelegate (weak delegate dies on auto-close!).
        // Uses DefaultImagePromiseDelegate.shared (off-main serial queue) + delayed-GC TempDragFileCache.
        let result = DragPayloadBuilder.prepareDragOut(
            items: selectedItems,
            sourceShelfID: store.id,
            promiseDelegate: nil,
            materializeVirtualFilesDirectory: Self.virtualDragTempDirectory()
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
            refreshItems(animateDropIn: false)
            return nil

        case .ready(let writers, let draggedIDs):
            clearValidationError()
            lastPreparedDragOutItemIDs = draggedIDs

            var draggingItems: [NSDraggingItem] = []
            draggingItems.reserveCapacity(writers.count)

            let localPoint = convert(event.locationInWindow, from: nil)
            let fallbackIcon = NSImage(systemSymbolName: "doc.on.doc.fill", accessibilityDescription: "Dragged Item")
                ?? NSImage(size: NSSize(width: 44, height: 44))
            fallbackIcon.size = NSSize(width: 44, height: 44)

            for (index, writer) in writers.enumerated() {
                let dragItem = NSDraggingItem(pasteboardWriter: writer)
                let offset = CGFloat(min(index, 4)) * 5.0
                let dragRect = NSRect(
                    x: localPoint.x - 22 + offset,
                    y: localPoint.y - 22 - offset,
                    width: 44,
                    height: 44
                )
                let preview: NSImage
                if index < selectedItems.count && index < 3 {
                    preview = ThumbnailCache.shared.synchronousPreview(
                        for: selectedItems[index],
                        size: CGSize(width: 44, height: 44),
                        scale: 2.0
                    )
                } else {
                    preview = fallbackIcon
                }
                // Pure value capture of `preview` (P1-09: zero strong capture of `self`!)
                dragItem.setDraggingFrame(dragRect, contents: preview)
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

    // MARK: - NSDraggingDestination (P0-03, P0-06, P0-07, P2-04)

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isClosed, store.state != .closing, !isSelfDrop(sender), canAcceptDrag(sender) else {
            setDropTargeted(false)
            return []
        }

        setDropTargeted(true)
        ShelfFeedback.perform(.dragEntered)
        onDragEntered?()
        return resolvedDropOperation(for: sender)
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isClosed, store.state != .closing, !isSelfDrop(sender), canAcceptDrag(sender) else {
            return []
        }
        return resolvedDropOperation(for: sender)
    }

    override public func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropTargeted(false)
        onDragExited?()
    }

    override public func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !isClosed && store.state != .closing && !isSelfDrop(sender) && canAcceptDrag(sender)
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setDropTargeted(false)

        guard !isClosed, store.state != .closing, !isSelfDrop(sender) else {
            return false
        }

        let pasteboard = sender.draggingPasteboard
        let syncPayloads = PasteboardCodec.readPayloads(from: pasteboard)
        let hasDirectFilePayloads = syncPayloads.contains {
            if case .file = $0 { return true }
            return false
        }

        // P0-03: Prefer `NSFilePromiseReceiver` for external apps (Photos.app / Apple Mail / Safari)
        // whenever no direct disk `.file` payloads were already provided. Inter-shelf drags already
        // carry exact native payloads via `PasteboardCodec`.
        if !isOtherShelfDrop(sender) && !hasDirectFilePayloads {
            let promiseReceivers = (pasteboard.readObjects(
                forClasses: [NSFilePromiseReceiver.self],
                options: nil
            ) as? [NSFilePromiseReceiver]) ?? []

            if !promiseReceivers.isEmpty {
                clearValidationError()
                ingestFilePromises(promiseReceivers)
                return true
            }
        }

        guard !syncPayloads.isEmpty else {
            return false
        }

        clearValidationError()
        let inserted = store.append(payloads: syncPayloads)
        if inserted.isEmpty {
            // P2-04: Explicit subtle visual feedback when dropping duplicates
            showToast(message: "Already on shelf", symbolName: "info.circle.fill", duration: 2.0)
        } else {
            ShelfFeedback.perform(.itemDropped)
            refreshItems(animateDropIn: true)
            onItemsChanged?()
        }
        return true
    }

    /// Receives `NSFilePromiseReceiver` files off `@MainActor` via `filePromiseCache` (P0-03).
    public func ingestFilePromises(_ receivers: [NSFilePromiseReceiver]) {
        guard !isClosed, store.state != .closing, !receivers.isEmpty else { return }

        isReceivingFilePromises = true
        let label = receivers.count == 1 ? "Receiving promised file…" : "Receiving \(receivers.count) promised files…"
        showToast(message: label, symbolName: "arrow.down.circle.fill", duration: 10.0)

        filePromiseCache.receivePromises(
            receivers,
            onFileReceived: { [weak self] result in
                guard let self, !self.isClosed, self.store.state != .closing else { return }
                switch result {
                case .success(let filePayload):
                    let inserted = self.store.append(payloads: [.file(filePayload)])
                    if !inserted.isEmpty {
                        self.refreshItems(animateDropIn: true)
                        self.onItemsChanged?()
                    }
                case .failure(let error):
                    self.showValidationError("Promise failed: \(error.localizedDescription)")
                }
            },
            onAllCompleted: { [weak self] in
                guard let self, !self.isClosed, self.store.state != .closing else { return }
                self.isReceivingFilePromises = false
                ShelfFeedback.perform(.itemDropped)
                self.toastBanner.dismissImmediately()
                self.refreshItems(animateDropIn: false)
                self.onItemsChanged?()
            }
        )
    }

    // MARK: - NSDraggingSource

    public func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        let draggedIDs = activeDragSessions[ObjectIdentifier(session)] ?? lastPreparedDragOutItemIDs
        let sessionItems = draggedIDs.isEmpty
            ? store.items
            : store.items.filter { draggedIDs.contains($0.id) }
        return allowedOperationMask(for: context, items: sessionItems)
    }

    public func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        ShelfMotion.animateDragOutDimming(views: [headerView, titleButton], dimmed: true)
    }

    public func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        ShelfMotion.animateDragOutDimming(views: [headerView, titleButton], dimmed: false)
        let sessionKey = ObjectIdentifier(session)
        let draggedIDs = activeDragSessions.removeValue(forKey: sessionKey) ?? []
        activeDragSessionOrder.removeAll { $0 == sessionKey }
        let shiftHeld = NSEvent.modifierFlags.contains(.shift)

        guard !operation.isEmpty else {
            handleDragOutCompletion(for: [], operation: operation, shiftHeld: shiftHeld)
            return
        }
        handleDragOutCompletion(for: draggedIDs, operation: operation, shiftHeld: shiftHeld)
    }

    // MARK: - NSFilePromiseProviderDelegate (Safe Off-Main Fallback, P0-04)

    nonisolated public func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        Self.fallbackPromiseQueue
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        if let provider = filePromiseProvider as? QuickShelfImagePromiseProvider {
            return provider.suggestedFileName
        }
        return "Image.png"
    }

    nonisolated public func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        guard let provider = filePromiseProvider as? QuickShelfImagePromiseProvider else {
            completionHandler(nil)
            return
        }
        do {
            try provider.pngData.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    // MARK: - Menus & Command Bar

    public func openCommandBar() {
        guard !isClosed else { return }
        let entries = buildCommandBarEntries()
        commandBar.onExecute = { [weak self] entry in
            self?.executeCommandBarEntry(entry)
        }
        commandBar.show(anchoredTo: headerView, entries: entries, shelfColor: store.color)
    }

    public func buildCommandBarEntries() -> [CommandBarEntry] {
        let targets = activeTargetItems()
        let hasItems = !targets.isEmpty
        let fileURLs = targets.compactMap { item -> URL? in
            if case .file(let f) = item.payload { return f.url }
            return nil
        }
        let hasFiles = !fileURLs.isEmpty
        let hasImages = targets.contains(where: \.isImageFile)
        let hasPDFOrImages = targets.contains { $0.isPDFFile || $0.isImageFile }

        var entries: [CommandBarEntry] = []

        if hasItems {
            entries.append(CommandBarEntry(
                id: "action.zip",
                title: "Compress to ZIP",
                subtitle: "Create offline .zip archive",
                symbolName: "archivebox.fill",
                category: .quickAction
            ))
        }
        if hasPDFOrImages {
            entries.append(CommandBarEntry(
                id: "action.mergePDF",
                title: "Create / Merge PDF",
                subtitle: "Combine PDFs and images into one PDF",
                symbolName: "doc.richtext.fill",
                category: .quickAction
            ))
            entries.append(CommandBarEntry(
                id: "action.ocr",
                title: "OCR Extract Text",
                subtitle: "Recognize text offline & copy to clipboard",
                symbolName: "text.viewfinder",
                category: .quickAction
            ))
        }
        if hasImages {
            entries.append(CommandBarEntry(
                id: "action.compressImages",
                title: "Compress Images",
                subtitle: "Reduce image file size & strip metadata",
                symbolName: "arrow.down.right.and.arrow.up.left",
                category: .quickAction
            ))
            for preset in ImageResizePreset.allCases {
                entries.append(CommandBarEntry(
                    id: "action.resize.\(preset.rawValue)",
                    title: "Resize Images · \(preset.displayName)",
                    subtitle: "Create resized copies preserving orientation",
                    symbolName: "arrow.up.left.and.arrow.down.right",
                    category: .quickAction
                ))
            }
            for format in ImageConvertFormat.supportedFormats() {
                entries.append(CommandBarEntry(
                    id: "action.convert.\(format.rawValue)",
                    title: "Convert Images to \(format.displayName)",
                    subtitle: "Export .\(format.fileExtension) copies offline",
                    symbolName: "photo.badge.arrow.down",
                    category: .quickAction
                ))
            }
        }
        if hasFiles {
            entries.append(CommandBarEntry(
                id: "action.batchRename",
                title: fileURLs.count == 1 ? "Rename File…" : "Batch Rename \(fileURLs.count) Files…",
                subtitle: "Prefix, suffix, find & replace, or sequential",
                symbolName: "pencil",
                shortcutHint: "↩",
                category: .quickAction
            ))
            entries.append(CommandBarEntry(
                id: "action.copyPaths",
                title: "Copy Path(s)",
                subtitle: "Copy POSIX file paths to clipboard",
                symbolName: "doc.on.doc",
                category: .quickAction
            ))
            entries.append(CommandBarEntry(
                id: "action.revealFinder",
                title: "Reveal in Finder",
                subtitle: "Select files in Finder",
                symbolName: "folder",
                category: .quickAction
            ))
            entries.append(CommandBarEntry(
                id: "action.trash",
                title: "Move to Trash",
                subtitle: "Move selected files to macOS Trash",
                symbolName: "trash",
                shortcutHint: "⌘⌫",
                category: .quickAction
            ))
        }
        if hasItems {
            entries.append(CommandBarEntry(
                id: "action.quickLook",
                title: "Quick Look",
                subtitle: "Preview shelf items",
                symbolName: "eye",
                shortcutHint: "Space",
                category: .quickAction
            ))
            entries.append(CommandBarEntry(
                id: "action.share",
                title: "Share…",
                subtitle: "Open macOS Share Sheet",
                symbolName: "square.and.arrow.up",
                category: .quickAction
            ))
        }

        // Shelf Commands
        entries.append(CommandBarEntry(
            id: "shelf.toggleDetail",
            title: isDetailExpanded ? "Collapse to Compact Shelf" : "Expand Detail View",
            symbolName: isDetailExpanded ? "rectangle.compress.vertical" : "rectangle.expand.vertical",
            shortcutHint: "⇥",
            category: .shelf
        ))
        if isDetailExpanded {
            entries.append(CommandBarEntry(
                id: "shelf.toggleLayout",
                title: detailView.layoutMode == .grid ? "Switch to List Layout" : "Switch to Grid Layout",
                symbolName: detailView.layoutMode == .grid ? "list.bullet" : "square.grid.2x2",
                category: .shelf
            ))
        }
        entries.append(CommandBarEntry(
            id: "shelf.dockLeft",
            title: "Dock to Left Edge",
            symbolName: "sidebar.left",
            shortcutHint: "⇧←",
            category: .shelf
        ))
        entries.append(CommandBarEntry(
            id: "shelf.dockRight",
            title: "Dock to Right Edge",
            symbolName: "sidebar.right",
            shortcutHint: "⇧→",
            category: .shelf
        ))
        entries.append(CommandBarEntry(
            id: "shelf.togglePin",
            title: store.isPinned ? "Unpin Shelf" : "Pin Shelf",
            symbolName: store.isPinned ? "pin.slash" : "pin.fill",
            shortcutHint: "⌘P",
            category: .shelf
        ))
        entries.append(CommandBarEntry(
            id: "shelf.rename",
            title: "Rename Shelf…",
            symbolName: "character.cursor.ibeam",
            shortcutHint: "⌘R",
            category: .shelf
        ))
        if hasItems {
            entries.append(CommandBarEntry(
                id: "shelf.clear",
                title: "Clear Items (Keep Shelf Open)",
                symbolName: "eraser.fill",
                shortcutHint: "⌥×",
                category: .shelf
            ))
        }
        entries.append(CommandBarEntry(
            id: "shelf.new",
            title: "New Shelf",
            symbolName: "plus.rectangle.on.rectangle",
            shortcutHint: "⌘N",
            category: .shelf
        ))
        entries.append(CommandBarEntry(
            id: "shelf.close",
            title: "Close Shelf",
            symbolName: "xmark.circle",
            shortcutHint: "⌘W",
            category: .shelf
        ))

        // 8 Shelf Colors
        for color in ShelfColor.allCases {
            entries.append(CommandBarEntry(
                id: "color.\(color.rawValue)",
                title: "Color: \(color.displayName)",
                symbolName: "circle.fill",
                category: .color,
                swatchColor: color
            ))
        }

        // Common Open With apps
        if !fileURLs.isEmpty {
            for app in OpenWithResolver.commonApplications(for: fileURLs).prefix(6) {
                entries.append(CommandBarEntry(
                    id: "openWith.\(app.bundleURL.path)",
                    title: "Open With \(app.displayName)",
                    subtitle: app.isDefault ? "Default Application" : nil,
                    symbolName: "arrow.up.forward.app",
                    category: .openWith
                ))
            }
        }

        return entries
    }

    public func executeCommandBarEntry(_ entry: CommandBarEntry) {
        guard !isClosed else { return }
        let targets = activeTargetItems()

        switch entry.id {
        case "action.zip":
            runCompressToZIP(items: targets)
        case "action.mergePDF":
            runMergePDF(items: targets)
        case "action.ocr":
            runOCRExtractText(items: targets)
        case "action.compressImages":
            runCompressImages(items: targets)
        case "action.batchRename":
            presentBatchRenameUI(items: targets)
        case "action.copyPaths":
            copyPaths(items: targets, shellEscaped: NSEvent.modifierFlags.contains(.option))
        case "action.revealFinder":
            revealInFinder(items: targets)
        case "action.trash":
            moveToTrash(items: targets)
        case "action.quickLook":
            onRequestQuickLook?(targets.map(\.id))
        case "action.share":
            presentShareSheet(items: targets, anchorView: headerView.moreButton)
        case "shelf.toggleDetail":
            onRequestToggleDetail?(!isDetailExpanded)
        case "shelf.toggleLayout":
            detailView.layoutMode = detailView.layoutMode == .grid ? .list : .grid
            onDetailPreferredSizeChanged?()
        case "shelf.dockLeft":
            onRequestDock?(.left)
        case "shelf.dockRight":
            onRequestDock?(.right)
        case "shelf.togglePin":
            store.setPinned(!store.isPinned)
            ShelfFeedback.perform(.actionCompleted)
            refreshItems(animateDropIn: false)
        case "shelf.rename":
            beginShelfRename()
        case "shelf.clear":
            store.clearAll(keepOpen: true)
            refreshItems(animateDropIn: false)
            onItemsChanged?()
        case "shelf.new":
            onRequestNewShelf?()
        case "shelf.close":
            store.requestClose()
        default:
            if entry.id.hasPrefix("action.resize.") {
                let raw = String(entry.id.dropFirst("action.resize.".count))
                if let preset = ImageResizePreset(rawValue: raw) {
                    runResizeImages(items: targets, preset: preset)
                }
            } else if entry.id.hasPrefix("action.convert.") {
                let raw = String(entry.id.dropFirst("action.convert.".count))
                if let format = ImageConvertFormat(rawValue: raw) {
                    runConvertImages(items: targets, format: format)
                }
            } else if entry.id.hasPrefix("color.") {
                let raw = String(entry.id.dropFirst("color.".count))
                if let color = ShelfColor(rawValue: raw) {
                    store.setColor(color)
                    refreshItems(animateDropIn: false)
                }
            } else if entry.id.hasPrefix("openWith.") {
                let path = String(entry.id.dropFirst("openWith.".count))
                openWithApplication(items: targets, appURL: URL(fileURLWithPath: path))
            }
        }
    }

    public func buildActionMenu() -> NSMenu {
        let menu = NSMenu()
        let targets = activeTargetItems()
        let hasItems = !targets.isEmpty
        let fileURLs = targets.compactMap { item -> URL? in
            if case .file(let f) = item.payload { return f.url }
            return nil
        }
        let hasFiles = !fileURLs.isEmpty
        let hasImages = targets.contains(where: \.isImageFile)
        let hasPDFOrImages = targets.contains { $0.isPDFFile || $0.isImageFile }

        let cmdBarItem = NSMenuItem(title: "Command Bar…", action: #selector(menuOpenCommandBar), keyEquivalent: "k")
        cmdBarItem.target = self
        menu.addItem(cmdBarItem)

        if hasItems {
            menu.addItem(.separator())

            let zipItem = NSMenuItem(title: "Compress to ZIP", action: #selector(menuCompressZIP), keyEquivalent: "")
            zipItem.target = self
            menu.addItem(zipItem)

            if hasPDFOrImages {
                let pdfItem = NSMenuItem(title: "Create / Merge PDF", action: #selector(menuMergePDF), keyEquivalent: "")
                pdfItem.target = self
                menu.addItem(pdfItem)
            }

            if hasImages {
                let resizeParent = NSMenuItem(title: "Resize Images", action: nil, keyEquivalent: "")
                let resizeSub = NSMenu()
                for preset in ImageResizePreset.allCases {
                    let subItem = NSMenuItem(title: preset.displayName, action: #selector(menuResizeImage(_:)), keyEquivalent: "")
                    subItem.target = self
                    subItem.representedObject = preset.rawValue
                    resizeSub.addItem(subItem)
                }
                resizeParent.submenu = resizeSub
                menu.addItem(resizeParent)

                let convertParent = NSMenuItem(title: "Convert Images", action: nil, keyEquivalent: "")
                let convertSub = NSMenu()
                for format in ImageConvertFormat.supportedFormats() {
                    let subItem = NSMenuItem(title: format.displayName, action: #selector(menuConvertImage(_:)), keyEquivalent: "")
                    subItem.target = self
                    subItem.representedObject = format.rawValue
                    convertSub.addItem(subItem)
                }
                convertParent.submenu = convertSub
                menu.addItem(convertParent)

                let compressItem = NSMenuItem(title: "Compress Images", action: #selector(menuCompressImages), keyEquivalent: "")
                compressItem.target = self
                menu.addItem(compressItem)
            }

            if hasPDFOrImages {
                let ocrItem = NSMenuItem(title: "OCR Extract Text", action: #selector(menuOCRExtract), keyEquivalent: "")
                ocrItem.target = self
                menu.addItem(ocrItem)
            }

            if hasFiles {
                let renameTitle = fileURLs.count == 1 ? "Rename File…" : "Batch Rename…"
                let renameItem = NSMenuItem(title: renameTitle, action: #selector(menuBatchRename), keyEquivalent: "")
                renameItem.target = self
                menu.addItem(renameItem)

                let apps = OpenWithResolver.commonApplications(for: fileURLs)
                if !apps.isEmpty {
                    let openWithParent = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
                    let sub = NSMenu()
                    for app in apps {
                        let title = app.isDefault ? "\(app.displayName) (Default)" : app.displayName
                        let appItem = NSMenuItem(title: title, action: #selector(menuOpenWith(_:)), keyEquivalent: "")
                        appItem.target = self
                        appItem.representedObject = app.bundleURL
                        if !isHeadless {
                            let icon = NSWorkspace.shared.icon(forFile: app.bundleURL.path)
                            icon.size = NSSize(width: 16, height: 16)
                            appItem.image = icon
                        }
                        sub.addItem(appItem)
                    }
                    openWithParent.submenu = sub
                    menu.addItem(openWithParent)
                }
            }

            let shareItem = NSMenuItem(title: "Share…", action: #selector(menuShare), keyEquivalent: "")
            shareItem.target = self
            menu.addItem(shareItem)

            if hasFiles {
                let copyPathItem = NSMenuItem(title: "Copy Path(s)", action: #selector(menuCopyPaths), keyEquivalent: "")
                copyPathItem.target = self
                menu.addItem(copyPathItem)

                let copyEscapedItem = NSMenuItem(title: "Copy Shell-Escaped Path(s)", action: #selector(menuCopyShellPaths), keyEquivalent: "")
                copyEscapedItem.target = self
                copyEscapedItem.isAlternate = true
                copyEscapedItem.keyEquivalentModifierMask = .option
                menu.addItem(copyEscapedItem)

                let revealItem = NSMenuItem(title: "Reveal in Finder", action: #selector(menuRevealInFinder), keyEquivalent: "")
                revealItem.target = self
                menu.addItem(revealItem)

                let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(menuMoveToTrash), keyEquivalent: "")
                trashItem.target = self
                menu.addItem(trashItem)
            }
        }

        menu.addItem(.separator())
        appendShelfManagementItems(to: menu)
        return menu
    }

    public func buildHeaderContextMenu() -> NSMenu {
        let menu = NSMenu()
        appendShelfManagementItems(to: menu)
        return menu
    }

    private func appendShelfManagementItems(to menu: NSMenu) {
        let renameShelfItem = NSMenuItem(title: "Rename Shelf…", action: #selector(menuRenameShelf), keyEquivalent: "")
        renameShelfItem.target = self
        menu.addItem(renameShelfItem)

        let swatchItem = ShelfCompactHeaderView.makeColorSwatchMenuItem(selectedColor: store.color) { [weak self] color in
            guard let self, !self.isClosed else { return }
            self.store.setColor(color)
            self.refreshItems(animateDropIn: false)
        }
        menu.addItem(swatchItem)

        menu.addItem(.separator())

        let pinItem = NSMenuItem(
            title: store.isPinned ? "Unpin Shelf" : "Pin Shelf",
            action: #selector(menuTogglePin),
            keyEquivalent: ""
        )
        pinItem.target = self
        menu.addItem(pinItem)

        let dockLeftItem = NSMenuItem(title: "Dock to Left Edge", action: #selector(menuDockLeft), keyEquivalent: "")
        dockLeftItem.target = self
        menu.addItem(dockLeftItem)

        let dockRightItem = NSMenuItem(title: "Dock to Right Edge", action: #selector(menuDockRight), keyEquivalent: "")
        dockRightItem.target = self
        menu.addItem(dockRightItem)

        let detailItem = NSMenuItem(
            title: isDetailExpanded ? "Collapse to Compact" : "Expand Detail View",
            action: #selector(menuToggleDetail),
            keyEquivalent: ""
        )
        detailItem.target = self
        menu.addItem(detailItem)

        menu.addItem(.separator())

        let clearItem = NSMenuItem(title: "Clear Items", action: #selector(menuClearKeepOpen), keyEquivalent: "")
        clearItem.target = self
        clearItem.isEnabled = !store.items.isEmpty
        menu.addItem(clearItem)

        let newShelfItem = NSMenuItem(title: "New Shelf", action: #selector(menuNewShelf), keyEquivalent: "")
        newShelfItem.target = self
        menu.addItem(newShelfItem)

        let closeItem = NSMenuItem(title: "Close Shelf", action: #selector(menuCloseShelf), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)
    }

    // MARK: - Offline Quick Action Execution (All 8 Actions)

    public func runCompressToZIP(items: [ShelfItem], destinationDirectory: URL? = nil) {
        launchActionTask { [weak self] in
            let baseName = await MainActor.run { self?.store.customName }
            let result = try await ZipCompressionAction.compress(
                items: items,
                archiveBaseName: baseName,
                destinationDirectory: destinationDirectory
            )
            await MainActor.run {
                self?.handleOutputActionSuccess(result: result)
            }
        }
    }

    public func runMergePDF(items: [ShelfItem], destinationDirectory: URL? = nil) {
        launchActionTask { [weak self] in
            let baseName = await MainActor.run { self?.store.customName ?? "Merged" }
            let result = try await PDFMergeAction.merge(
                items: items,
                outputBaseName: baseName,
                destinationDirectory: destinationDirectory
            )
            await MainActor.run {
                self?.handleOutputActionSuccess(result: result)
            }
        }
    }

    public func runResizeImages(items: [ShelfItem], preset: ImageResizePreset, outputDirectory: URL? = nil) {
        launchActionTask { [weak self] in
            let options = ImageResizeOptions(preset: preset, outputDirectory: outputDirectory)
            let result = try await ImageProcessingAction.resize(items: items, options: options)
            await MainActor.run {
                self?.handleOutputActionSuccess(result: result)
            }
        }
    }

    public func runConvertImages(items: [ShelfItem], format: ImageConvertFormat, outputDirectory: URL? = nil) {
        launchActionTask { [weak self] in
            let result = try await ImageProcessingAction.convert(
                items: items,
                to: format,
                quality: 0.85,
                outputDirectory: outputDirectory
            )
            await MainActor.run {
                self?.handleOutputActionSuccess(result: result)
            }
        }
    }

    public func runCompressImages(items: [ShelfItem], outputDirectory: URL? = nil) {
        launchActionTask { [weak self] in
            let options = ImageCompressOptions(quality: 0.72, stripMetadata: true, outputDirectory: outputDirectory)
            let result = try await ImageProcessingAction.compress(items: items, options: options)
            await MainActor.run {
                self?.handleOutputActionSuccess(result: result)
            }
        }
    }

    public func runOCRExtractText(items: [ShelfItem]) {
        launchActionTask { [weak self] in
            let ocr = try await OCRExtractAction.extractText(from: items)
            await MainActor.run {
                guard let self, !self.isClosed, self.store.state != .closing else { return }
                let text = ocr.combinedText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    self.showToast(message: "No text detected", symbolName: "text.viewfinder", duration: 3.0)
                    return
                }
                if !self.isHeadless {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(text, forType: .string)
                }
                ShelfFeedback.perform(.actionCompleted)
                self.showToast(
                    message: "Copied recognized text",
                    symbolName: "text.viewfinder",
                    actionTitle: "Add to Shelf",
                    duration: 4.5,
                    onAction: { [weak self] in
                        guard let self, !self.isClosed, self.store.state != .closing else { return }
                        _ = self.store.append(payloads: [.text(TextPayload(plainText: text))])
                        self.refreshItems(animateDropIn: true)
                        self.onItemsChanged?()
                    }
                )
            }
        }
    }

    public func presentBatchRenameUI(items: [ShelfItem]) {
        let fileItems = items.filter {
            if case .file = $0.payload { return true }
            return false
        }
        guard !fileItems.isEmpty else { return }

        if fileItems.count == 1 {
            if !isDetailExpanded {
                onRequestToggleDetail?(true)
            }
            detailView.beginInlineRename(itemID: fileItems[0].id)
            return
        }

        guard !isHeadless else { return }

        let alert = NSAlert()
        alert.messageText = "Batch Rename \(fileItems.count) Files"
        alert.informativeText = "Choose a rename mode and enter the pattern."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 84))
        let modePopup = NSPopUpButton(frame: NSRect(x: 0, y: 56, width: 320, height: 24), pullsDown: false)
        modePopup.addItems(withTitles: ["Add Prefix", "Add Suffix", "Find & Replace", "Sequential (Base_001)"])

        let primaryField = NSTextField(frame: NSRect(x: 0, y: 28, width: 320, height: 22))
        primaryField.placeholderString = "Prefix / Suffix / Find / Base Name"

        let replaceField = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
        replaceField.placeholderString = "Replacement (used for Find & Replace)"

        accessory.addSubview(modePopup)
        accessory.addSubview(primaryField)
        accessory.addSubview(replaceField)
        alert.accessoryView = accessory

        elevateAlertAboveShelf(alert)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let input = primaryField.stringValue
        let rule: BatchRenameRule
        switch modePopup.indexOfSelectedItem {
        case 0:
            rule = .addPrefix(input)
        case 1:
            rule = .addSuffix(input)
        case 2:
            rule = .findAndReplace(find: input, replace: replaceField.stringValue, caseSensitive: false)
        default:
            rule = .sequential(baseName: input.isEmpty ? "Item" : input, startIndex: 1, zeroPadWidth: 3)
        }
        executeBatchRename(items: fileItems, rule: rule)
    }

    public func executeBatchRename(items: [ShelfItem], rule: BatchRenameRule) {
        let plan = BatchRenameAction.preview(items: items, rule: rule)
        guard !plan.isEmpty else { return }
        if plan.contains(where: \.hasConflict) {
            showValidationError("Rename conflict detected — check target names.")
            return
        }

        launchActionTask { [weak self] in
            let renamed = try await BatchRenameAction.execute(plan: plan)
            await MainActor.run {
                guard let self, !self.isClosed, self.store.state != .closing else { return }
                for entry in renamed {
                    self.store.replaceFileURL(itemID: entry.itemID, newURL: entry.newURL)
                }
                ShelfFeedback.perform(.actionCompleted)
                self.refreshItems(animateDropIn: false)
                self.onItemsChanged?()
                self.showToast(
                    message: "Renamed \(renamed.count) \(renamed.count == 1 ? "file" : "files")",
                    symbolName: "pencil.circle.fill",
                    duration: 3.5
                )
            }
        }
    }

    public func openWithApplication(items: [ShelfItem], appURL: URL) {
        let urls = items.compactMap { item -> URL? in
            if case .file(let f) = item.payload { return f.url }
            return nil
        }
        guard !urls.isEmpty, !isHeadless else { return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: config, completionHandler: nil)
    }

    public func presentShareSheet(items: [ShelfItem], anchorView: NSView) {
        guard !isHeadless, !items.isEmpty else { return }
        var shareItems: [Any] = []
        for item in items {
            switch item.payload {
            case .file(let f):
                shareItems.append(f.url)
            case .url(let u):
                shareItems.append(u.url)
            case .text(let t):
                shareItems.append(t.plainText)
            case .image(let img):
                if let url = try? TempDragFileCache.materializeSync(
                    pngData: img.pngData,
                    suggestedFileName: img.suggestedFileName,
                    in: Self.virtualDragTempDirectory()
                ) {
                    shareItems.append(url)
                } else if let nsImg = NSImage(data: img.pngData) {
                    shareItems.append(nsImg)
                }
            }
        }
        guard !shareItems.isEmpty else { return }
        let picker = NSSharingServicePicker(items: shareItems)
        picker.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
    }

    public func copyPaths(items: [ShelfItem], shellEscaped: Bool) {
        let paths = items.compactMap { item -> String? in
            guard case .file(let f) = item.payload else { return nil }
            return shellEscaped ? ShelfItemRowView.shellEscaped(f.url.path) : f.url.path
        }
        guard !paths.isEmpty else { return }
        if !isHeadless {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(paths.joined(separator: "\n"), forType: .string)
        }
        showToast(
            message: paths.count == 1 ? "Copied path" : "Copied \(paths.count) paths",
            symbolName: "doc.on.clipboard.fill",
            duration: 2.5
        )
    }

    public func revealInFinder(items: [ShelfItem]) {
        let urls = items.compactMap { item -> URL? in
            if case .file(let f) = item.payload { return f.url }
            return nil
        }
        guard !urls.isEmpty, !isHeadless else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    public func moveToTrash(items: [ShelfItem]) {
        let filePairs: [(id: ShelfItemID, url: URL)] = items.compactMap { item in
            guard case .file(let f) = item.payload else { return nil }
            return (item.id, f.url)
        }
        guard !filePairs.isEmpty else { return }

        let shouldConfirm = currentSettings().confirmBeforeTrash
        if shouldConfirm && !isHeadless {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = filePairs.count == 1
                ? "Move “\(filePairs[0].url.lastPathComponent)” to Trash?"
                : "Move \(filePairs.count) files to Trash?"
            alert.informativeText = "You can recover them from the macOS Trash."
            alert.addButton(withTitle: "Move to Trash")
            alert.addButton(withTitle: "Cancel")
            elevateAlertAboveShelf(alert)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        let ids = filePairs.map(\.id)
        let urls = filePairs.map(\.url)

        launchActionTask { [weak self] in
            _ = try await SafeTrashAction.moveToTrash(urls: urls)
            await MainActor.run {
                guard let self, !self.isClosed, self.store.state != .closing else { return }
                self.store.removeItems(ids: ids)
                guard !self.isClosed, self.store.state != .closing else { return }
                ShelfFeedback.perform(.actionCompleted)
                self.refreshItems(animateDropIn: false)
                self.onItemsChanged?()
                self.showToast(
                    message: "Moved \(urls.count) \(urls.count == 1 ? "file" : "files") to Trash",
                    symbolName: "trash.fill",
                    duration: 3.0
                )
            }
        }
    }

    private func elevateAlertAboveShelf(_ alert: NSAlert) {
        let shelfLevel = window?.level.rawValue ?? (NSWindow.Level.modalPanel.rawValue + 1)
        let elevated = min(
            NSWindow.Level.popUpMenu.rawValue - 1,
            max(alert.window.level.rawValue, shelfLevel + 1)
        )
        alert.window.level = NSWindow.Level(rawValue: elevated)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func handleOutputActionSuccess(result: QuickActionResult) {
        guard !isClosed, store.state != .closing else { return }
        let newPayloads = result.outputURLs.map { url in
            ShelfItemPayload.file(PasteboardCodec.makeFilePayload(url: url))
        }
        if !newPayloads.isEmpty {
            _ = store.append(payloads: newPayloads)
            refreshItems(animateDropIn: true)
            onItemsChanged?()
        }
        ShelfFeedback.perform(.actionCompleted)
        let urlsToReveal = result.outputURLs
        showToast(
            message: result.title,
            symbolName: "checkmark.circle.fill",
            actionTitle: urlsToReveal.isEmpty ? nil : "Reveal",
            duration: 3.8,
            onAction: urlsToReveal.isEmpty ? nil : { [weak self] in
                guard let self, !self.isHeadless else { return }
                NSWorkspace.shared.activateFileViewerSelecting(urlsToReveal)
            }
        )
    }

    private func launchActionTask(_ work: @escaping @Sendable () async throws -> Void) {
        let taskID = UUID()
        let task = Task { [weak self] in
            do {
                try await work()
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, !self.isClosed, self.store.state != .closing else { return }
                    self.showValidationError(error.localizedDescription)
                }
            }
            await MainActor.run { [weak self] in
                _ = self?.actionTasks.removeValue(forKey: taskID)
            }
        }
        actionTasks[taskID] = task
    }

    // MARK: - Menu ObjC Selectors

    @objc private func menuOpenCommandBar() { openCommandBar() }
    @objc private func menuCompressZIP() { runCompressToZIP(items: activeTargetItems()) }
    @objc private func menuMergePDF() { runMergePDF(items: activeTargetItems()) }
    @objc private func menuCompressImages() { runCompressImages(items: activeTargetItems()) }
    @objc private func menuOCRExtract() { runOCRExtractText(items: activeTargetItems()) }
    @objc private func menuBatchRename() { presentBatchRenameUI(items: activeTargetItems()) }
    @objc private func menuShare() { presentShareSheet(items: activeTargetItems(), anchorView: headerView.moreButton) }
    @objc private func menuCopyPaths() { copyPaths(items: activeTargetItems(), shellEscaped: false) }
    @objc private func menuCopyShellPaths() { copyPaths(items: activeTargetItems(), shellEscaped: true) }
    @objc private func menuRevealInFinder() { revealInFinder(items: activeTargetItems()) }
    @objc private func menuMoveToTrash() { moveToTrash(items: activeTargetItems()) }
    @objc private func menuRenameShelf() { beginShelfRename() }
    @objc private func menuTogglePin() {
        store.setPinned(!store.isPinned)
        ShelfFeedback.perform(.actionCompleted)
        refreshItems(animateDropIn: false)
    }
    @objc private func menuDockLeft() { onRequestDock?(.left) }
    @objc private func menuDockRight() { onRequestDock?(.right) }
    @objc private func menuToggleDetail() { onRequestToggleDetail?(!isDetailExpanded) }
    @objc private func menuClearKeepOpen() {
        store.clearAll(keepOpen: true)
        refreshItems(animateDropIn: false)
        onItemsChanged?()
    }
    @objc private func menuNewShelf() { onRequestNewShelf?() }
    @objc private func menuCloseShelf() { store.requestClose() }

    @objc private func menuResizeImage(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let preset = ImageResizePreset(rawValue: raw) {
            runResizeImages(items: activeTargetItems(), preset: preset)
        }
    }

    @objc private func menuConvertImage(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let format = ImageConvertFormat(rawValue: raw) {
            runConvertImages(items: activeTargetItems(), format: format)
        }
    }

    @objc private func menuOpenWith(_ sender: NSMenuItem) {
        if let appURL = sender.representedObject as? URL {
            openWithApplication(items: activeTargetItems(), appURL: appURL)
        }
    }

    // MARK: - Private Helpers & Setup

    private static func virtualDragTempDirectory() -> URL {
        if HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("QuickShelfHeadlessDragTemp", isDirectory: true)
                .standardizedFileURL
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("com.quickshelf.QuickShelf", isDirectory: true)
            .appendingPathComponent("DragTemp", isDirectory: true)
            .standardizedFileURL
    }

    private func isSelfDrop(_ sender: any NSDraggingInfo) -> Bool {
        // P0-07: Check ShelfDraggingSource protocol, window identity, AND pasteboard source ID
        if let source = sender.draggingSource as? any ShelfDraggingSource, source.sourceShelfID == store.id {
            return true
        }
        if let sourceView = sender.draggingSource as? NSView,
           let myWindow = self.window,
           sourceView.window === myWindow {
            return true
        }
        if PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard) == store.id {
            return true
        }
        return false
    }

    private func isOtherShelfDrop(_ sender: any NSDraggingInfo) -> Bool {
        if let source = sender.draggingSource as? any ShelfDraggingSource, source.sourceShelfID != store.id {
            return true
        }
        if let pbShelfID = PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard), pbShelfID != store.id {
            return true
        }
        return false
    }

    private func resolvedDropOperation(for sender: any NSDraggingInfo) -> NSDragOperation {
        // P0-06: Inter-shelf drags default to `.move` (Option = `.copy`); external drops default to `.copy`
        if isOtherShelfDrop(sender) {
            return NSEvent.modifierFlags.contains(.option) ? .copy : .move
        }
        return .copy
    }

    private func canAcceptDrag(_ sender: any NSDraggingInfo) -> Bool {
        sender.draggingPasteboard.availableType(from: Self.supportedContentTypes) != nil
    }

    private func setDropTargeted(_ targeted: Bool) {
        isDropTargeted = targeted
        surfaceView.isDropTargeted = targeted
        compactStackView.isDropTargeted = targeted
    }

    private func currentSettings() -> ShelfSettings {
        onSettingsLookup?() ?? ShelfSettings()
    }

    private func makeTitleTooltip(for items: [ShelfItem]) -> String {
        guard !items.isEmpty else {
            return "Drop files, folders, text, images, or links here"
        }
        let base = store.displayTitle
        let totalBytes = store.totalFileSizeBytes
        let sizeSuffix = totalBytes > 0
            ? " · \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            : ""
        let hint = isDetailExpanded ? "Click or press Tab to collapse" : "Click or press Tab to inspect"
        return "\(base)\(sizeSuffix) — \(hint)"
    }

    private func setupUI() {
        wantsLayer = true
        layer?.masksToBounds = false

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceView)

        detailView.translatesAutoresizingMaskIntoConstraints = false
        detailView.isHidden = true

        let container = surfaceView.contentContainer
        container.addSubview(headerView)
        container.addSubview(compactStackView)
        container.addSubview(detailView)
        container.addSubview(titleButton)
        container.addSubview(toastBanner)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),

            headerView.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            headerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            titleButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            titleButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            titleButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),

            compactStackView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            compactStackView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            compactStackView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            compactStackView.bottomAnchor.constraint(equalTo: titleButton.topAnchor, constant: -2),

            detailView.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            detailView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            detailView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            detailView.bottomAnchor.constraint(equalTo: titleButton.topAnchor, constant: -2),

            toastBanner.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            toastBanner.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            toastBanner.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8)
        ])
    }

    private func wireSubviewCallbacks() {
        // Header callbacks
        headerView.onCloseOrClear = { [weak self] clearKeepOpen in
            guard let self, !self.isClosed else { return }
            if clearKeepOpen {
                // P1-06: Option+Click × clears items while keeping shelf open
                self.store.clearAll(keepOpen: true)
                self.refreshItems(animateDropIn: false)
                self.onItemsChanged?()
            } else {
                self.store.requestClose()
            }
        }

        headerView.onTogglePin = { [weak self] in
            guard let self, !self.isClosed else { return }
            self.store.setPinned(!self.store.isPinned)
            ShelfFeedback.perform(.actionCompleted)
            self.refreshItems(animateDropIn: false)
        }

        headerView.onOpenMoreMenu = { [weak self] anchorView in
            guard let self, !self.isClosed, !self.isHeadless else { return }
            let menu = self.buildActionMenu()
            let origin = NSPoint(x: 0, y: anchorView.bounds.minY - 4)
            menu.popUp(positioning: nil, at: origin, in: anchorView)
        }

        headerView.onContextMenuRequested = { [weak self] _ in
            self?.buildHeaderContextMenu()
        }

        // Compact stack callbacks
        compactStackView.onBeginDragAll = { [weak self] event in
            guard let self, !self.isClosed, !self.store.items.isEmpty else { return }
            self.beginDragOut(for: self.store.items.map(\.id), event: event)
        }

        compactStackView.onDoubleClickTopItem = { [weak self] in
            guard let self, !self.isClosed, let first = self.store.items.first else { return }
            self.detailView.reload(items: self.store.items)
            self.detailView.openItems(ids: [first.id])
        }

        // Bottom title button callbacks
        titleButton.onToggleExpand = { [weak self] in
            guard let self, !self.isClosed else { return }
            self.onRequestToggleDetail?(!self.isDetailExpanded)
        }

        titleButton.onCommitRename = { [weak self] newName in
            guard let self, !self.isClosed else { return }
            self.store.setCustomName(newName)
            self.refreshItems(animateDropIn: false)
        }

        titleButton.onContextMenuRequested = { [weak self] _ in
            self?.buildHeaderContextMenu()
        }

        // Inline Detail View callbacks
        detailView.onBeginDrag = { [weak self] itemIDs, event in
            self?.beginDragOut(for: itemIDs, event: event)
        }

        detailView.onRemoveItems = { [weak self] itemIDs in
            guard let self, !self.isClosed else { return }
            self.store.removeItems(ids: itemIDs)
            guard !self.isClosed, self.store.state != .closing else { return }
            self.refreshItems(animateDropIn: false)
            self.onItemsChanged?()
        }

        detailView.onClearAll = { [weak self] keepOpen in
            guard let self, !self.isClosed else { return }
            self.store.clearAll(keepOpen: keepOpen)
            guard !self.isClosed, self.store.state != .closing else { return }
            self.refreshItems(animateDropIn: false)
            self.onItemsChanged?()
        }

        detailView.onQuickLook = { [weak self] itemIDs in
            self?.onRequestQuickLook?(itemIDs)
        }

        detailView.onOpenCommandBar = { [weak self] in
            self?.openCommandBar()
        }

        detailView.onMoveToTrash = { [weak self] itemIDs in
            guard let self else { return }
            let targets = self.store.items.filter { itemIDs.contains($0.id) }
            self.moveToTrash(items: targets)
        }

        detailView.onOpenWithApp = { [weak self] itemIDs, appURL in
            guard let self else { return }
            let targets = self.store.items.filter { itemIDs.contains($0.id) }
            self.openWithApplication(items: targets, appURL: appURL)
        }

        detailView.onFileRenamed = { [weak self] itemID, newURL in
            guard let self, !self.isClosed else { return }
            self.store.replaceFileURL(itemID: itemID, newURL: newURL)
            self.refreshItems(animateDropIn: false)
            self.onItemsChanged?()
        }

        detailView.onLayoutModeChanged = { [weak self] _ in
            self?.onDetailPreferredSizeChanged?()
        }

        detailView.onErrorMessage = { [weak self] msg in
            self?.showValidationError(msg)
        }

        detailView.onStatusToast = { [weak self] msg in
            self?.showToast(message: msg, symbolName: "checkmark.circle.fill", duration: 2.8)
        }
    }
}
