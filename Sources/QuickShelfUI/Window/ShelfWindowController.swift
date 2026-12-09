import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class ShelfWindowController: NSObject, ShelfPresenter, NSWindowDelegate {
    public let store: ShelfStore
    public let panel: ShelfPanel
    public let dropView: ShelfDropView
    public let dockController: ShelfDockController
    public let quickLookCoordinator: QuickLookCoordinator

    public var shelfID: ShelfID { store.id }
    public var currentFrame: CGRect { panel.frame }
    public private(set) var isPresented: Bool = false
    public private(set) var isDetailExpanded: Bool = false
    public private(set) var isDocked: Bool = false
    public private(set) var isHiddenByToggle: Bool = false
    public private(set) var animationGeneration: UInt64 = 0

    private var settingsProvider: (() -> ShelfSettings)?
    private var onRequestNewShelf: (() -> Void)?

    private var isHeadless: Bool {
        HeadlessRuntime.isHeadless(configuration: store.configuration)
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    nonisolated(unsafe) private var graceTimer: Timer?
    private var isClosing: Bool = false
    private var isProgrammaticFrameChange: Bool = false
    private var gracePressedExtensionCount: Int = 0
    private let maxLiveGracePressedExtensions: Int = 25 // Up to ~10s while user is still holding a file to drop
    private var dockedTabView: ShelfDockedTabView?
    private var customVisibleFrameForTesting: CGRect?

    public init(
        store: ShelfStore,
        settingsProvider: (() -> ShelfSettings)? = nil,
        onRequestNewShelf: (() -> Void)? = nil
    ) {
        self.store = store
        self.settingsProvider = settingsProvider
        self.onRequestNewShelf = onRequestNewShelf

        let initialSize = store.configuration.defaultPanelSize
        let contentRect = NSRect(origin: .zero, size: initialSize)
        self.panel = ShelfPanel(contentRect: contentRect)
        self.dropView = ShelfDropView(store: store, frame: NSRect(origin: .zero, size: initialSize))
        self.dockController = ShelfDockController()
        self.quickLookCoordinator = QuickLookCoordinator(ownerPanel: nil)
        super.init()

        quickLookCoordinator.attach(to: panel)
        panel.quickLookCoordinator = quickLookCoordinator

        dropView.autoresizingMask = [.width, .height]
        panel.contentView = dropView
        panel.delegate = self

        applyCurrentSettingsToSubsystems()
        wirePanelResponderChain()
        wireDropViewCallbacks()
        wireDockCallbacks()
        wireQuickLookCallbacks()
    }

    deinit {
        graceTimer?.invalidate()
        graceTimer = nil
    }

    /// Injectable safe visible frame for deterministic unit tests (bypasses `NSScreen.screens` variance).
    public func setVisibleFrameForTesting(_ frame: CGRect?) {
        customVisibleFrameForTesting = frame
    }

    // MARK: - ShelfPresenter Lifecycle

    public func showNear(origin: CGPoint) {
        guard !isClosing else { return }

        animationGeneration &+= 1
        let gen = animationGeneration

        isProgrammaticFrameChange = true
        panel.setFrameOrigin(origin)
        isProgrammaticFrameChange = false
        isPresented = true
        isHiddenByToggle = false

        if isHeadless {
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0
            if let rootLayer = dropView.layer {
                ShelfMotion.animatePopIn(layer: rootLayer)
            }
        } else {
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            ShelfFeedback.perform(.shelfSummoned)
            if let rootLayer = dropView.layer {
                ShelfMotion.animatePopIn(layer: rootLayer) { [weak self] in
                    guard let self, !self.isClosing, self.animationGeneration == gen else { return }
                }
            }
        }

        if store.configuration.autoDismissEmptyShelf,
           case .awaitingInitialDrop(reason: .shake) = store.state,
           store.items.isEmpty {
            gracePressedExtensionCount = 0
            scheduleGraceTimer(duration: store.configuration.emptyShakeGraceDuration)
        }
    }

    public func closeImmediately() {
        guard !isClosing else { return }
        isClosing = true
        isPresented = false
        animationGeneration &+= 1

        stopGraceTimer()

        quickLookCoordinator.teardown()
        dockController.teardown()
        dockedTabView?.prepareForClose()
        dockedTabView = nil

        dropView.prepareForClose()

        panel.clearAllCallbacks()
        panel.delegate = nil
        ShelfMotion.cancelWindowFrameAnimation(for: panel)
        panel.contentView?.layer?.removeAllAnimations()
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()

        settingsProvider = nil
        onRequestNewShelf = nil
    }

    public func flashValidationError(_ message: String) {
        guard !isClosing else { return }
        dropView.showValidationError(message)
    }

    public func handleDropViewUpdate() {
        guard !isClosing, store.state != .closing else { return }
        dropView.refreshItems(animateDropIn: false)
        dockController.refreshActiveTabView(store: store)
        if !store.items.isEmpty || !store.configuration.autoDismissEmptyShelf {
            stopGraceTimer()
        }
        if isDetailExpanded && !isDocked {
            resizePanelForCurrentDetailCount(animated: !isHeadless)
        }
        if quickLookCoordinator.isPreviewActive {
            let idx = dropView.detailView.selectedItemIndexForQuickLook()
            quickLookCoordinator.updateSelection(items: store.items, selectedIndex: idx)
        }
    }

    public func updateForStoreChange() {
        guard !isClosing, store.state != .closing else { return }
        applyCurrentSettingsToSubsystems()
        handleDropViewUpdate()
    }

    public func clampToAvailableScreens(_ safeVisibleFrames: [CGRect]) {
        guard !isClosing, !safeVisibleFrames.isEmpty else { return }
        animationGeneration &+= 1

        if isDocked, let edge = dockController.dockedEdge {
            // Re-anchor docked tab to nearest surviving display
            let nearestClamped = ShelfPositioner.clampFrame(panel.frame, into: safeVisibleFrames, edgeInset: 0)
            let targetScreen = safeVisibleFrames.first(where: { $0.contains(CGPoint(x: nearestClamped.midX, y: nearestClamped.midY)) })
                ?? safeVisibleFrames[0]
            let newDockedFrame = ShelfDockController.computeDockedFrame(
                edge: edge,
                anchorMidY: nearestClamped.midY,
                safeVisibleFrame: targetScreen
            )
            setPanelFrameProgrammatically(newDockedFrame, animated: false)
            if let savedUndocked = dockController.undockedFrame {
                let clampedUndocked = ShelfPositioner.clampFrame(
                    savedUndocked,
                    into: safeVisibleFrames,
                    edgeInset: store.configuration.screenEdgeInset
                )
                dockController.markDocked(edge: edge, previousFrame: clampedUndocked)
            }
            return
        }

        let clamped = ShelfPositioner.clampFrame(
            panel.frame,
            into: safeVisibleFrames,
            edgeInset: store.configuration.screenEdgeInset
        )
        setPanelFrameProgrammatically(clamped, animated: false)
    }

    public func setHidden(_ hidden: Bool) {
        guard !isClosing else { return }
        isHiddenByToggle = hidden
        guard !isHeadless else { return }
        if hidden {
            quickLookCoordinator.closePreview()
            dropView.commandBar.dismiss()
            dockController.hideTooltip()
            panel.orderOut(nil)
        } else if isPresented {
            panel.orderFrontRegardless()
        }
    }

    // MARK: - Inline Detail View Expansion (Top-Center Anchored, P1-09)

    public func toggleDetailView(animated: Bool = true) {
        setDetailExpanded(!isDetailExpanded, animated: animated)
    }

    public func setDetailExpanded(_ expanded: Bool, animated: Bool = true) {
        guard !isClosing, store.state != .closing else { return }
        if isDocked && expanded {
            undock(animated: false)
        }
        guard isDetailExpanded != expanded else { return }

        animationGeneration &+= 1
        let gen = animationGeneration
        isDetailExpanded = expanded
        dropView.setDetailExpanded(expanded)

        let safeFrame = resolvedSafeVisibleFrame(for: panel.frame)
        let targetSize: CGSize
        let duration: TimeInterval

        if expanded {
            targetSize = dropView.detailView.preferredContentSize(for: store.items.count)
            duration = animated ? 0.25 : 0
        } else {
            targetSize = store.configuration.defaultPanelSize
            duration = animated ? 0.21 : 0
        }

        // Top-center anchored downward growth, strictly clamped inside safeVisibleFrame (P1-09)
        let targetFrame = ShelfPositioner.computeExpandedFrame(
            from: panel.frame,
            targetSize: targetSize,
            safeVisibleFrame: safeFrame,
            edgeInset: 10
        )

        ShelfFeedback.perform(.actionCompleted)
        setPanelFrameProgrammatically(targetFrame, animated: animated, duration: duration, generation: gen)
    }

    // MARK: - Dock to Screen Edge / Undock (P1-05)

    public func toggleDock(animated: Bool = true) {
        if isDocked {
            undock(animated: animated)
        } else {
            let screenFrame = resolvedScreenFrame(for: panel.frame)
            let nearest = ShelfDockController.nearestEdge(for: panel.frame, in: screenFrame)
            dock(to: nearest, animated: animated)
        }
    }

    public func dock(to edge: ShelfDockEdge, animated: Bool = true) {
        guard !isClosing, store.state != .closing else { return }
        if isDocked && dockController.dockedEdge == edge {
            return
        }

        animationGeneration &+= 1
        let gen = animationGeneration

        dropView.commandBar.dismiss()
        quickLookCoordinator.closePreview()

        let previousFrame = isDocked ? (dockController.undockedFrame ?? panel.frame) : panel.frame
        if isDetailExpanded {
            isDetailExpanded = false
            dropView.setDetailExpanded(false)
        }

        let compactRestoreFrame = CGRect(
            origin: CGPoint(
                x: previousFrame.midX - store.configuration.defaultPanelSize.width * 0.5,
                y: previousFrame.maxY - store.configuration.defaultPanelSize.height
            ),
            size: store.configuration.defaultPanelSize
        )
        dockController.markDocked(edge: edge, previousFrame: compactRestoreFrame)
        isDocked = true
        store.setDockEdge(edge)

        let safeFrame = resolvedSafeVisibleFrame(for: previousFrame)
        let dockedFrame = ShelfDockController.computeDockedFrame(
            edge: edge,
            anchorMidY: previousFrame.midY,
            safeVisibleFrame: safeFrame
        )

        dockedTabView?.prepareForClose()
        let tabView = dockController.makeDockedTabView(store: store, edge: edge) as? ShelfDockedTabView
        tabView?.frame = NSRect(origin: .zero, size: dockedFrame.size)
        tabView?.autoresizingMask = [.width, .height]
        dockedTabView = tabView

        if let tabView {
            panel.contentView = tabView
        }

        ShelfFeedback.perform(.edgeSnap)
        setPanelFrameProgrammatically(dockedFrame, animated: animated, duration: animated ? 0.24 : 0, generation: gen)
    }

    public func undock(animated: Bool = true) {
        guard !isClosing, store.state != .closing, isDocked else { return }

        animationGeneration &+= 1
        let gen = animationGeneration

        let previousEdge = dockController.dockedEdge
        let savedFrame = dockController.markUndocked()
        isDocked = false
        store.setDockEdge(nil)

        dockedTabView?.prepareForClose()
        dockedTabView = nil

        let safeFrames = resolvedAllSafeVisibleFrames()
        let fallbackSize = store.configuration.defaultPanelSize
        let rawRestore = savedFrame ?? CGRect(
            x: panel.frame.midX - fallbackSize.width * 0.5,
            y: panel.frame.midY - fallbackSize.height * 0.5,
            width: fallbackSize.width,
            height: fallbackSize.height
        )
        let restoredFrame = ShelfPositioner.clampFrame(
            rawRestore,
            into: safeFrames,
            edgeInset: store.configuration.screenEdgeInset
        )

        dropView.frame = NSRect(origin: .zero, size: restoredFrame.size)
        dropView.autoresizingMask = [.width, .height]
        panel.contentView = dropView
        dropView.refreshItems(animateDropIn: false)

        ShelfFeedback.perform(.edgeSnap)
        setPanelFrameProgrammatically(restoredFrame, animated: animated, duration: animated ? 0.24 : 0, generation: gen)

        applyCurrentSettingsToSubsystems()
        dockController.scheduleAutoRetractIfEligible(
            edge: previousEdge,
            isPinned: store.isPinned,
            isDragging: false,
            hasOpenPopover: dropView.commandBar.isShown
        )
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        guard !isClosing else { return }
        store.requestClose()
    }

    public func windowDidMove(_ notification: Notification) {
        guard !isClosing, !isProgrammaticFrameChange, !isDocked, !isHeadless else { return }
        applyCurrentSettingsToSubsystems()
        guard dockController.snapToScreenEdge else { return }

        let allScreenFrames = NSScreen.screens.map(\.frame)
        guard !allScreenFrames.isEmpty else { return }
        let activeScreenFrame = resolvedScreenFrame(for: panel.frame)

        if let outerEdge = dockController.evaluateDragMove(
            panelFrame: panel.frame,
            screenFrame: activeScreenFrame,
            allScreenFrames: allScreenFrames
        ) {
            dock(to: outerEdge, animated: true)
        }
    }

    // MARK: - Private Wiring

    private func applyCurrentSettingsToSubsystems() {
        guard let settings = settingsProvider?() else { return }
        dockController.snapToScreenEdge = settings.snapToScreenEdge
        dockController.autoRetractDockedShelves = settings.autoRetractDockedShelves
        ShelfFeedback.hapticsEnabled = settings.hapticFeedbackEnabled
        ShelfFeedback.soundsEnabled = settings.soundEffectsEnabled
    }

    private func wirePanelResponderChain() {
        panel.onEscapeShouldCloseChildFirst = { [weak self] in
            guard let self, !self.isClosing else { return false }
            if self.dropView.commandBar.isShown {
                self.dropView.commandBar.dismiss()
                return true
            }
            if self.isDetailExpanded {
                self.setDetailExpanded(false, animated: true)
                return true
            }
            return false
        }

        panel.onEscapePressed = { [weak self] in
            self?.store.requestClose()
        }

        panel.onCloseRequested = { [weak self] in
            self?.store.requestClose()
        }

        panel.onPasteRequested = { [weak self] in
            self?.dropView.pasteFromGeneralPasteboard()
        }

        panel.onCopyRequested = { [weak self] in
            self?.dropView.copyActiveItemsToPasteboard()
        }

        panel.onToggleDetailRequested = { [weak self] in
            self?.toggleDetailView(animated: true)
        }

        panel.onQuickLookRequested = { [weak self] in
            guard let self, !self.isClosing, !self.store.items.isEmpty else { return }
            let idx = self.isDetailExpanded ? self.dropView.detailView.selectedItemIndexForQuickLook() : 0
            self.quickLookCoordinator.togglePreview(for: self.store.items, selectedIndex: idx)
        }

        panel.onCommandBarRequested = { [weak self] in
            self?.dropView.openCommandBar()
        }

        panel.onToggleDockRequested = { [weak self] in
            self?.toggleDock(animated: true)
        }

        panel.onDockToEdgeRequested = { [weak self] edge in
            self?.dock(to: edge, animated: true)
        }

        panel.onTogglePinRequested = { [weak self] in
            guard let self, !self.isClosing else { return }
            self.store.setPinned(!self.store.isPinned)
            ShelfFeedback.perform(.actionCompleted)
            self.updateForStoreChange()
        }

        panel.onSelectAllRequested = { [weak self] in
            guard let self, self.isDetailExpanded else { return }
            self.dropView.detailView.selectAll()
        }

        panel.onRenameRequested = { [weak self] in
            guard let self, !self.isClosing else { return }
            if self.isDetailExpanded && self.dropView.detailView.selectedItemIDs.count == 1 {
                self.dropView.detailView.beginInlineRenameSelectedItem()
            } else {
                self.dropView.beginShelfRename()
            }
        }

        panel.onOpenSelectedRequested = { [weak self] in
            guard let self, !self.isClosing else { return }
            if self.isDetailExpanded {
                self.dropView.detailView.openSelectedItems()
            } else if let first = self.store.items.first {
                self.dropView.detailView.reload(items: self.store.items)
                self.dropView.detailView.openItems(ids: [first.id])
            }
        }

        panel.onFindRequested = { [weak self] in
            guard let self, !self.isClosing else { return }
            if !self.isDetailExpanded {
                self.setDetailExpanded(true, animated: true)
            }
            self.dropView.detailView.focusSearchField()
        }

        panel.onNewShelfRequested = { [weak self] in
            self?.onRequestNewShelf?()
        }

        panel.onRemoveSelectedRequested = { [weak self] in
            guard let self, !self.isClosing, self.isDetailExpanded else { return }
            let ids = Array(self.dropView.detailView.selectedItemIDs)
            guard !ids.isEmpty else { return }
            self.store.removeItems(ids: ids)
            guard !self.isClosing, self.store.state != .closing else { return }
            self.handleDropViewUpdate()
        }

        panel.onMoveToTrashRequested = { [weak self] in
            guard let self, !self.isClosing, self.isDetailExpanded else { return }
            let targets = self.dropView.activeTargetItems()
            guard !targets.isEmpty else { return }
            self.dropView.moveToTrash(items: targets)
        }

        panel.onArrowNavigationRequested = { [weak self] keyCode, shiftHeld in
            guard let self, !self.isClosing, self.isDetailExpanded else { return false }
            let handled = self.dropView.detailView.navigateSelection(keyCode: keyCode, extendSelection: shiftHeld)
            if handled && self.quickLookCoordinator.isPreviewActive {
                let idx = self.dropView.detailView.selectedItemIndexForQuickLook()
                self.quickLookCoordinator.updateSelection(items: self.store.items, selectedIndex: idx)
            }
            return handled
        }

        panel.onFlagsChanged = { [weak self] flags in
            self?.dropView.setOptionKeyHeld(flags.contains(.option))
        }

        panel.onKeyWindowStateChanged = { [weak self] isKey in
            guard let self, !self.isClosing else { return }
            self.dropView.setKeyWindowActive(isKey)
            if isKey {
                // P0-13: Lightweight revalidation whenever shelf becomes key
                _ = self.store.revalidateFiles(removeMissing: false)
                self.dockController.cancelAutoRetract()
            } else {
                let settings = self.settingsProvider?() ?? ShelfSettings()
                if settings.closeDetailOnOutsideClick && self.isDetailExpanded {
                    self.setDetailExpanded(false, animated: true)
                }
            }
        }
    }

    private func wireDropViewCallbacks() {
        dropView.onDragEntered = { [weak self] in
            self?.stopGraceTimer()
            self?.dockController.cancelAutoRetract()
        }

        dropView.onDragExited = { [weak self] in
            self?.rescheduleGraceTimerIfAwaitingShake()
        }

        dropView.onItemsChanged = { [weak self] in
            self?.handleDropViewUpdate()
        }

        dropView.onRequestToggleDetail = { [weak self] expand in
            self?.setDetailExpanded(expand, animated: true)
        }

        dropView.onRequestDock = { [weak self] edge in
            self?.dock(to: edge, animated: true)
        }

        dropView.onRequestNewShelf = { [weak self] in
            self?.onRequestNewShelf?()
        }

        dropView.onRequestQuickLook = { [weak self] itemIDs in
            guard let self, !self.isClosing else { return }
            let items = self.store.items
            guard !items.isEmpty else { return }
            let selectedIdx: Int
            if let firstID = itemIDs.first, let idx = items.firstIndex(where: { $0.id == firstID }) {
                selectedIdx = idx
            } else {
                selectedIdx = 0
            }
            self.quickLookCoordinator.togglePreview(for: items, selectedIndex: selectedIdx)
        }

        dropView.onSettingsLookup = { [weak self] in
            self?.settingsProvider?() ?? ShelfSettings()
        }

        dropView.onDetailPreferredSizeChanged = { [weak self] in
            guard let self, !self.isClosing, self.isDetailExpanded, !self.isDocked else { return }
            self.resizePanelForCurrentDetailCount(animated: !self.isHeadless)
        }
    }

    private func wireDockCallbacks() {
        dockController.onRequestExpandFromDock = { [weak self] in
            self?.undock(animated: true)
        }

        dockController.onRequestAutoRetract = { [weak self] edge in
            guard let self, !self.isClosing, !self.isDocked, !self.store.isPinned else { return }
            self.dock(to: edge, animated: true)
        }

        dockController.onDragHoverExpand = { [weak self] in
            self?.undock(animated: true)
        }

        dockController.onDropOntoDockedTab = { [weak self] payloads, promises in
            guard let self, !self.isClosing, self.store.state != .closing else { return }
            if !promises.isEmpty && !payloads.contains(where: { if case .file = $0 { return true }; return false }) {
                self.dropView.ingestFilePromises(promises)
            } else if !payloads.isEmpty {
                _ = self.store.append(payloads: payloads)
                ShelfFeedback.perform(.itemDropped)
                self.handleDropViewUpdate()
            }
        }
    }

    private func wireQuickLookCallbacks() {
        quickLookCoordinator.onKeyNavigation = { [weak self] keyCode in
            guard let self, !self.isClosing else { return false }
            if self.isDetailExpanded {
                let handled = self.dropView.detailView.navigateSelection(keyCode: keyCode, extendSelection: false)
                if handled {
                    let idx = self.dropView.detailView.selectedItemIndexForQuickLook()
                    self.quickLookCoordinator.updateSelection(items: self.store.items, selectedIndex: idx)
                }
                return handled
            }
            let count = self.store.items.count
            guard count > 1 else { return false }
            let delta = (keyCode == 124 || keyCode == 125) ? 1 : -1
            let nextIdx = (self.quickLookCoordinator.currentPreviewIndex + delta + count) % count
            self.quickLookCoordinator.updateSelection(items: self.store.items, selectedIndex: nextIdx)
            return true
        }
    }

    // MARK: - Frame Geometry Helpers

    private func resizePanelForCurrentDetailCount(animated: Bool) {
        animationGeneration &+= 1
        let gen = animationGeneration
        let targetSize = dropView.detailView.preferredContentSize(for: store.items.count)
        let safeFrame = resolvedSafeVisibleFrame(for: panel.frame)
        let targetFrame = ShelfPositioner.computeExpandedFrame(
            from: panel.frame,
            targetSize: targetSize,
            safeVisibleFrame: safeFrame,
            edgeInset: 10
        )
        setPanelFrameProgrammatically(targetFrame, animated: animated, duration: animated ? 0.20 : 0, generation: gen)
    }

    private func setPanelFrameProgrammatically(
        _ targetFrame: CGRect,
        animated: Bool,
        duration: TimeInterval = 0,
        generation: UInt64? = nil
    ) {
        let token = generation ?? animationGeneration
        isProgrammaticFrameChange = true

        if !animated || duration <= 0 || isHeadless {
            ShelfMotion.cancelWindowFrameAnimation(for: panel)
            panel.setFrame(targetFrame, display: !isHeadless)
            isProgrammaticFrameChange = false
            return
        }

        ShelfMotion.animateWindowFrame(panel, to: targetFrame, duration: duration) { [weak self] in
            guard let self, !self.isClosing, self.animationGeneration == token else { return }
            self.isProgrammaticFrameChange = false
        }
    }

    private func resolvedScreenFrame(for frame: CGRect) -> CGRect {
        if let custom = customVisibleFrameForTesting {
            return custom
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? panel.screen ?? NSScreen.main {
            return screen.frame
        }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func resolvedSafeVisibleFrame(for frame: CGRect) -> CGRect {
        if let custom = customVisibleFrameForTesting {
            return custom
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) ?? panel.screen ?? NSScreen.main {
            return ShelfPositioner.safeVisibleFrame(
                for: screen.frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top
            )
        }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func resolvedAllSafeVisibleFrames() -> [CGRect] {
        if let custom = customVisibleFrameForTesting {
            return [custom]
        }
        let frames = NSScreen.screens.map { screen in
            ShelfPositioner.safeVisibleFrame(
                for: screen.frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top
            )
        }
        return frames.isEmpty ? [CGRect(x: 0, y: 0, width: 1440, height: 900)] : frames
    }

    // MARK: - Grace Timer

    private func scheduleGraceTimer(duration: TimeInterval) {
        stopGraceTimer()
        guard store.configuration.autoDismissEmptyShelf else { return }
        guard duration > 0 else {
            handleGraceTimerFired()
            return
        }

        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGraceTimerFired()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        graceTimer = timer
    }

    private func rescheduleGraceTimerIfAwaitingShake() {
        guard !isClosing,
              store.configuration.autoDismissEmptyShelf,
              case .awaitingInitialDrop(reason: .shake) = store.state,
              store.items.isEmpty,
              !dropView.isDropTargeted else {
            return
        }
        gracePressedExtensionCount = 0
        scheduleGraceTimer(duration: store.configuration.emptyShakeGraceDuration)
    }

    private func handleGraceTimerFired() {
        graceTimer = nil
        guard !isClosing,
              store.configuration.autoDismissEmptyShelf,
              case .awaitingInitialDrop(reason: .shake) = store.state,
              store.items.isEmpty,
              !dropView.isDropTargeted else {
            return
        }

        if !isHeadless && (NSEvent.pressedMouseButtons & 1) != 0 && gracePressedExtensionCount < maxLiveGracePressedExtensions {
            gracePressedExtensionCount += 1
            scheduleGraceTimer(duration: 0.4)
            return
        }

        store.handleEmptyGraceTimeout()
    }

    private func stopGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
    }
}
