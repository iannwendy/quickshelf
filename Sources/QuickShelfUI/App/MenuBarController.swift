import AppKit
import QuickShelfCore
import ServiceManagement

@MainActor
public final class StatusBarDropOverlayView: NSView {
    public static var supportedDraggedTypes: [NSPasteboard.PasteboardType] {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL,
            .string,
            .URL,
            .png,
            .tiff,
            .rtf,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            NSPasteboard.PasteboardType("com.compuserve.gif"),
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
        ]
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            let pbType = NSPasteboard.PasteboardType(promiseType)
            if !types.contains(pbType) {
                types.append(pbType)
            }
        }
        return types
    }

    public var isDropEnabled: Bool = true
    public var onHighlightChanged: (@MainActor (Bool) -> Void)?
    public var onDropPayloads: (@MainActor (_ payloads: [ShelfItemPayload], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void)?
    public var onDropPromises: (@MainActor (_ receivers: [NSFilePromiseReceiver], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        autoresizingMask = [.width, .height]
        registerForDraggedTypes(Self.supportedDraggedTypes)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    public override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isDropEnabled, !isInternalQuickShelfDrag(sender), canAcceptDrag(from: sender.draggingPasteboard) else {
            return []
        }
        onHighlightChanged?(true)
        ShelfFeedback.perform(.dragEntered)
        return .copy
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard isDropEnabled, !isInternalQuickShelfDrag(sender), canAcceptDrag(from: sender.draggingPasteboard) else {
            return []
        }
        return .copy
    }

    public override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onHighlightChanged?(false)
    }

    public override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isDropEnabled && !isInternalQuickShelfDrag(sender) && canAcceptDrag(from: sender.draggingPasteboard)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        defer { onHighlightChanged?(false) }
        guard isDropEnabled, !isInternalQuickShelfDrag(sender) else { return false }

        let pasteboard = sender.draggingPasteboard
        let (anchor, visibleFrame) = resolvedDropAnchor()

        let payloads = PasteboardCodec.readPayloads(from: pasteboard)
        let hasDirectFilePayload = payloads.contains {
            if case .file = $0 { return true }
            return false
        }
        let receivers = (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []

        // Match ShelfDropView (P0-03): prefer NSFilePromiseReceiver when no direct disk .file payloads exist
        if !hasDirectFilePayload && !receivers.isEmpty {
            onDropPromises?(receivers, anchor, visibleFrame)
            ShelfFeedback.perform(.itemDropped)
            return true
        }

        if !payloads.isEmpty {
            onDropPayloads?(payloads, anchor, visibleFrame)
            ShelfFeedback.perform(.itemDropped)
            return true
        }

        if !receivers.isEmpty {
            onDropPromises?(receivers, anchor, visibleFrame)
            ShelfFeedback.perform(.itemDropped)
            return true
        }

        return false
    }

    public override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        onHighlightChanged?(false)
    }

    private func isInternalQuickShelfDrag(_ sender: any NSDraggingInfo) -> Bool {
        if sender.draggingSource is any ShelfDraggingSource {
            return true
        }
        if PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard) != nil {
            return true
        }
        return false
    }

    private func canAcceptDrag(from pasteboard: NSPasteboard) -> Bool {
        if PasteboardCodec.hasSupportedContent(on: pasteboard) {
            return true
        }
        if let types = pasteboard.types {
            let promiseSet = Set(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
            if types.contains(where: { promiseSet.contains($0) }) {
                return true
            }
        }
        return false
    }

    private func resolvedDropAnchor() -> (anchorPoint: CGPoint, visibleFrame: CGRect) {
        let screenPoint: CGPoint
        if let window {
            let screenRect = window.convertToScreen(convert(bounds, to: nil))
            screenPoint = CGPoint(x: screenRect.midX, y: screenRect.minY - 12)
        } else {
            screenPoint = NSEvent.mouseLocation
        }

        if let screen = NSScreen.screens.first(where: { $0.frame.contains(screenPoint) })
            ?? NSScreen.main
            ?? NSScreen.screens.first {
            let safeFrame = ShelfPositioner.safeVisibleFrame(
                for: screen.frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top
            )
            return (screenPoint, safeFrame)
        }

        return (screenPoint, CGRect(x: 0, y: 0, width: 1440, height: 900))
    }
}

@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let onNewShelf: @MainActor () -> Void
    private let onNewClipboardShelf: @MainActor () -> Void
    private let onCloseAll: @MainActor () -> Void
    private let onToggleShake: @MainActor (Bool) -> Void
    private let onToggleShiftTrigger: @MainActor (Bool) -> Void
    private let onToggleNotchDrop: @MainActor (Bool) -> Void
    private let onQuit: @MainActor () -> Void
    private let onOpenSettings: @MainActor () -> Void
    private let onReopenRecentShelf: @MainActor (ShelfSnapshot) -> Void
    private let onOpenPinnedShelf: @MainActor (ShelfSnapshot) -> Void
    private let onDockPinnedShelf: @MainActor (ShelfSnapshot) -> Void
    private let onUnpinShelf: @MainActor (ShelfID) -> Void
    private let onClearRecentShelves: @MainActor () -> Void
    private let onHideShowAll: @MainActor () -> Void
    private let onDockAll: @MainActor () -> Void
    private let pinnedShelvesProvider: @MainActor () -> [ShelfSnapshot]
    private let recentShelvesProvider: @MainActor () -> [ShelfSnapshot]
    private let clipboardAvailableProvider: @MainActor () -> Bool
    private let shelvesHiddenProvider: @MainActor () -> Bool

    private let isHeadless: Bool
    private var statusItem: NSStatusItem?
    private var hasSymbolImage = false

    public let menu: NSMenu
    public let dropOverlayView: StatusBarDropOverlayView

    private var activeShelfCount = 0
    private var isShakeEnabled = true
    private var isShiftTriggerEnabled = true
    private var modifierTrigger: ModifierTrigger = .shift
    private var isNotchDropEnabled = true
    private var isMenuBarDropEnabled = true

    private var pinnedSnapshotsByID: [ShelfID: ShelfSnapshot] = [:]
    private var recentSnapshotsByID: [ShelfID: ShelfSnapshot] = [:]

    public init(
        onNewShelf: @escaping @MainActor () -> Void,
        onNewClipboardShelf: @escaping @MainActor () -> Void = {},
        onCloseAll: @escaping @MainActor () -> Void,
        onToggleShake: @escaping @MainActor (Bool) -> Void,
        onToggleShiftTrigger: @escaping @MainActor (Bool) -> Void = { _ in },
        onQuit: @escaping @MainActor () -> Void,
        onToggleNotchDrop: @escaping @MainActor (Bool) -> Void = { _ in },
        onOpenSettings: @escaping @MainActor () -> Void = {},
        onReopenRecentShelf: @escaping @MainActor (ShelfSnapshot) -> Void = { _ in },
        onOpenPinnedShelf: @escaping @MainActor (ShelfSnapshot) -> Void = { _ in },
        onDockPinnedShelf: @escaping @MainActor (ShelfSnapshot) -> Void = { _ in },
        onUnpinShelf: @escaping @MainActor (ShelfID) -> Void = { _ in },
        onClearRecentShelves: @escaping @MainActor () -> Void = {},
        onHideShowAll: @escaping @MainActor () -> Void = {},
        onDockAll: @escaping @MainActor () -> Void = {},
        onDropPayloads: @escaping @MainActor (_ payloads: [ShelfItemPayload], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void = { _, _, _ in },
        onDropPromises: @escaping @MainActor (_ receivers: [NSFilePromiseReceiver], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void = { _, _, _ in },
        pinnedShelvesProvider: @escaping @MainActor () -> [ShelfSnapshot] = { [] },
        recentShelvesProvider: @escaping @MainActor () -> [ShelfSnapshot] = { [] },
        clipboardAvailableProvider: @escaping @MainActor () -> Bool = { PasteboardCodec.hasSupportedContent(on: .general) },
        shelvesHiddenProvider: @escaping @MainActor () -> Bool = { false },
        isHeadless: Bool = false,
        initialVisible: Bool = true
    ) {
        self.onNewShelf = onNewShelf
        self.onNewClipboardShelf = onNewClipboardShelf
        self.onCloseAll = onCloseAll
        self.onToggleShake = onToggleShake
        self.onToggleShiftTrigger = onToggleShiftTrigger
        self.onToggleNotchDrop = onToggleNotchDrop
        self.onQuit = onQuit
        self.onOpenSettings = onOpenSettings
        self.onReopenRecentShelf = onReopenRecentShelf
        self.onOpenPinnedShelf = onOpenPinnedShelf
        self.onDockPinnedShelf = onDockPinnedShelf
        self.onUnpinShelf = onUnpinShelf
        self.onClearRecentShelves = onClearRecentShelves
        self.onHideShowAll = onHideShowAll
        self.onDockAll = onDockAll
        self.pinnedShelvesProvider = pinnedShelvesProvider
        self.recentShelvesProvider = recentShelvesProvider
        self.clipboardAvailableProvider = clipboardAvailableProvider
        self.shelvesHiddenProvider = shelvesHiddenProvider
        self.isHeadless = isHeadless

        self.menu = NSMenu(title: "QuickShelf")
        self.dropOverlayView = StatusBarDropOverlayView(frame: .zero)

        super.init()

        menu.autoenablesItems = false
        menu.delegate = self

        dropOverlayView.isDropEnabled = isMenuBarDropEnabled
        dropOverlayView.onDropPayloads = onDropPayloads
        dropOverlayView.onDropPromises = onDropPromises

        if !effectiveHeadless && initialVisible {
            installStatusItemIfNeeded()
        }

        rebuildMenu()
    }

    private func installStatusItemIfNeeded() {
        guard !effectiveHeadless, statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = item

        if let button = item.button {
            if let symbol = NSImage(systemSymbolName: "tray.2.fill", accessibilityDescription: "QuickShelf")
                ?? NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: "QuickShelf") {
                symbol.isTemplate = true
                button.image = symbol
                hasSymbolImage = true
            } else {
                button.title = "QS"
                hasSymbolImage = false
            }
            button.toolTip = "QuickShelf — Drop files here, or click to manage shelves"

            dropOverlayView.removeFromSuperview()
            dropOverlayView.frame = button.bounds
            dropOverlayView.onHighlightChanged = { [weak button] highlighted in
                button?.highlight(highlighted)
            }
            button.addSubview(dropOverlayView)
        }

        item.menu = menu
        item.isVisible = true
        updateActiveShelfCount(activeShelfCount)
    }

    private func removeStatusItemIfInstalled() {
        dropOverlayView.onHighlightChanged = nil
        dropOverlayView.removeFromSuperview()
        if let statusItem {
            statusItem.isVisible = false
            statusItem.menu = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private var effectiveHeadless: Bool {
        isHeadless
            || HeadlessRuntime.isHeadless()
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    public var isStatusItemInstalled: Bool {
        statusItem != nil
    }

    public func setVisible(_ visible: Bool) {
        if visible {
            installStatusItemIfNeeded()
        } else {
            removeStatusItemIfInstalled()
        }
    }

    public func setShakeEnabled(_ enabled: Bool) {
        isShakeEnabled = enabled
    }

    public func setShiftTriggerEnabled(_ enabled: Bool) {
        isShiftTriggerEnabled = enabled
        if enabled && modifierTrigger == .off {
            modifierTrigger = .shift
        } else if !enabled {
            modifierTrigger = .off
        }
    }

    public func setModifierTrigger(_ trigger: ModifierTrigger) {
        modifierTrigger = trigger
        isShiftTriggerEnabled = (trigger != .off)
    }

    public func setNotchDropEnabled(_ enabled: Bool) {
        isNotchDropEnabled = enabled
    }

    public func setMenuBarDropEnabled(_ enabled: Bool) {
        isMenuBarDropEnabled = enabled
        dropOverlayView.isDropEnabled = enabled
    }

    public func updateActiveShelfCount(_ count: Int) {
        activeShelfCount = max(0, count)
        guard let button = statusItem?.button else { return }
        if hasSymbolImage {
            button.title = activeShelfCount > 0 ? " \(activeShelfCount)" : ""
        } else {
            // P1-10: Never clear fallback "QS" title when SF Symbol failed to load
            button.title = activeShelfCount > 0 ? "QS \(activeShelfCount)" : "QS"
        }
    }

    public func teardown() {
        menu.delegate = nil
        dropOverlayView.onHighlightChanged = nil
        dropOverlayView.onDropPayloads = nil
        dropOverlayView.onDropPromises = nil
        dropOverlayView.removeFromSuperview()
        if let statusItem {
            statusItem.menu = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    // MARK: - NSMenuDelegate (P1-10 / P2-07 Dynamic Refresh)

    public func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    public func rebuildMenu() {
        menu.removeAllItems()
        pinnedSnapshotsByID.removeAll(keepingCapacity: true)
        recentSnapshotsByID.removeAll(keepingCapacity: true)

        // Creation actions
        let newShelfItem = NSMenuItem(title: "New Empty Shelf", action: #selector(handleNewShelf), keyEquivalent: "n")
        newShelfItem.target = self
        menu.addItem(newShelfItem)

        let clipboardItem = NSMenuItem(title: "New Shelf from Clipboard", action: #selector(handleNewClipboardShelf), keyEquivalent: "v")
        clipboardItem.target = self
        clipboardItem.isEnabled = clipboardAvailableProvider()
        menu.addItem(clipboardItem)

        menu.addItem(.separator())

        // Pinned Shelves (top-level section)
        let pinned = pinnedShelvesProvider()
        if !pinned.isEmpty {
            let header = NSMenuItem(title: "Pinned Shelves", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            for snapshot in pinned {
                pinnedSnapshotsByID[snapshot.id] = snapshot
                let title = "\(snapshot.title) (\(snapshot.items.count))"
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.image = Self.makeColorDotImage(for: snapshot.color)

                let submenu = NSMenu(title: snapshot.title)
                submenu.autoenablesItems = false

                let openItem = NSMenuItem(title: "Open Shelf", action: #selector(handleOpenPinnedShelf(_:)), keyEquivalent: "")
                openItem.target = self
                openItem.representedObject = snapshot.id.uuidString
                submenu.addItem(openItem)

                let dockItem = NSMenuItem(title: "Dock Shelf", action: #selector(handleDockPinnedShelf(_:)), keyEquivalent: "")
                dockItem.target = self
                dockItem.representedObject = snapshot.id.uuidString
                submenu.addItem(dockItem)

                submenu.addItem(.separator())

                let unpinItem = NSMenuItem(title: "Unpin Shelf", action: #selector(handleUnpinShelf(_:)), keyEquivalent: "")
                unpinItem.target = self
                unpinItem.representedObject = snapshot.id.uuidString
                submenu.addItem(unpinItem)

                item.submenu = submenu
                menu.addItem(item)
            }

            menu.addItem(.separator())
        }

        // Recent Shelves submenu (up to 10)
        let recent = Array(recentShelvesProvider().prefix(10))
        let recentRootItem = NSMenuItem(title: "Recent Shelves", action: nil, keyEquivalent: "")
        let recentSubmenu = NSMenu(title: "Recent Shelves")
        recentSubmenu.autoenablesItems = false

        if recent.isEmpty {
            let emptyItem = NSMenuItem(title: "No Recent Shelves", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            recentSubmenu.addItem(emptyItem)
        } else {
            let formatter = RelativeDateTimeFormatter()
            formatter.unitsStyle = .abbreviated
            let now = Date()

            for snapshot in recent {
                recentSnapshotsByID[snapshot.id] = snapshot
                let relTime = formatter.localizedString(for: snapshot.savedAt, relativeTo: now)
                let label = "\(snapshot.title) (\(snapshot.items.count)) · \(relTime)"
                let recentItem = NSMenuItem(title: label, action: #selector(handleReopenRecentShelf(_:)), keyEquivalent: "")
                recentItem.target = self
                recentItem.representedObject = snapshot.id.uuidString
                recentItem.image = Self.makeColorDotImage(for: snapshot.color)
                recentSubmenu.addItem(recentItem)
            }

            recentSubmenu.addItem(.separator())

            let clearRecentItem = NSMenuItem(
                title: "Clear Recent Shelves",
                action: #selector(handleClearRecentShelves),
                keyEquivalent: ""
            )
            clearRecentItem.target = self
            recentSubmenu.addItem(clearRecentItem)
        }

        recentRootItem.submenu = recentSubmenu
        menu.addItem(recentRootItem)

        menu.addItem(.separator())

        // Bulk shelf management
        let isHidden = shelvesHiddenProvider()
        let hideShowTitle = isHidden ? "Show All Shelves" : "Hide All Shelves"
        let hideShowItem = NSMenuItem(title: hideShowTitle, action: #selector(handleHideShowAll), keyEquivalent: "")
        hideShowItem.target = self
        hideShowItem.isEnabled = activeShelfCount > 0 || isHidden
        menu.addItem(hideShowItem)

        let dockAllItem = NSMenuItem(title: "Dock All Shelves", action: #selector(handleDockAll), keyEquivalent: "")
        dockAllItem.target = self
        dockAllItem.isEnabled = activeShelfCount > 0
        menu.addItem(dockAllItem)

        let closeAllItem = NSMenuItem(title: "Close All Shelves", action: #selector(handleCloseAll), keyEquivalent: "")
        closeAllItem.target = self
        closeAllItem.isEnabled = activeShelfCount > 0
        menu.addItem(closeAllItem)

        menu.addItem(.separator())

        // Trigger quick toggles
        let shakeItem = NSMenuItem(title: "Shake to Open Shelf", action: #selector(handleToggleShake), keyEquivalent: "")
        shakeItem.target = self
        shakeItem.state = isShakeEnabled ? .on : .off
        menu.addItem(shakeItem)

        let modifierTitle = modifierTrigger == .off
            ? "Hold Shift While Dragging"
            : "Hold \(modifierTrigger.displayName) While Dragging"
        let shiftItem = NSMenuItem(title: modifierTitle, action: #selector(handleToggleShiftTrigger), keyEquivalent: "")
        shiftItem.target = self
        shiftItem.state = isShiftTriggerEnabled ? .on : .off
        menu.addItem(shiftItem)

        let notchItem = NSMenuItem(title: "MacBook Notch / Top-Edge Drop", action: #selector(handleToggleNotchDrop), keyEquivalent: "")
        notchItem.target = self
        notchItem.state = isNotchDropEnabled ? .on : .off
        menu.addItem(notchItem)

        menu.addItem(.separator())

        // Preferences & Login
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        if effectiveHeadless {
            launchAtLoginItem.state = .off
        } else {
            launchAtLoginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit QuickShelf", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private static func makeColorDotImage(for color: ShelfColor) -> NSImage {
        let pointSize = NSSize(width: 10, height: 10)
        let pixelSize = 20
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSImage(size: pointSize)
        }
        rep.size = pointSize
        let fillColor = ShelfColorPalette.swatchColor(for: color)
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let rect = NSRect(origin: .zero, size: pointSize).insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(ovalIn: rect)
            fillColor.setFill()
            path.fill()
            NSColor.labelColor.withAlphaComponent(0.18).setStroke()
            path.lineWidth = 0.75
            path.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        let image = NSImage(size: pointSize)
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    // MARK: - Menu Actions

    @objc private func handleNewShelf() {
        onNewShelf()
    }

    @objc private func handleNewClipboardShelf() {
        onNewClipboardShelf()
    }

    @objc private func handleOpenPinnedShelf(_ sender: NSMenuItem) {
        guard let idStr = sender.representedObject as? String,
              let id = UUID(uuidString: idStr),
              let snapshot = pinnedSnapshotsByID[id] else {
            return
        }
        onOpenPinnedShelf(snapshot)
    }

    @objc private func handleDockPinnedShelf(_ sender: NSMenuItem) {
        guard let idStr = sender.representedObject as? String,
              let id = UUID(uuidString: idStr),
              let snapshot = pinnedSnapshotsByID[id] else {
            return
        }
        onDockPinnedShelf(snapshot)
    }

    @objc private func handleUnpinShelf(_ sender: NSMenuItem) {
        guard let idStr = sender.representedObject as? String,
              let id = UUID(uuidString: idStr) else {
            return
        }
        onUnpinShelf(id)
    }

    @objc private func handleReopenRecentShelf(_ sender: NSMenuItem) {
        guard let idStr = sender.representedObject as? String,
              let id = UUID(uuidString: idStr),
              let snapshot = recentSnapshotsByID[id] else {
            return
        }
        onReopenRecentShelf(snapshot)
    }

    @objc private func handleClearRecentShelves() {
        onClearRecentShelves()
    }

    @objc private func handleHideShowAll() {
        onHideShowAll()
    }

    @objc private func handleDockAll() {
        onDockAll()
    }

    @objc private func handleCloseAll() {
        onCloseAll()
    }

    @objc private func handleToggleShake() {
        let next = !isShakeEnabled
        setShakeEnabled(next)
        onToggleShake(next)
    }

    @objc private func handleToggleShiftTrigger() {
        let next = !isShiftTriggerEnabled
        setShiftTriggerEnabled(next)
        onToggleShiftTrigger(next)
    }

    @objc private func handleToggleNotchDrop() {
        let next = !isNotchDropEnabled
        setNotchDropEnabled(next)
        onToggleNotchDrop(next)
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleToggleLaunchAtLogin() {
        guard !effectiveHeadless else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @objc private func handleQuit() {
        onQuit()
    }
}
