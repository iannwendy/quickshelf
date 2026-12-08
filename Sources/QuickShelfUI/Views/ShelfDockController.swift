import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class ShelfDockController: NSObject {
    public static let edgeSnapThreshold: CGFloat = 12.0
    public static let edgeDwellDuration: TimeInterval = 0.12
    public static let autoRetractIdleDelay: TimeInterval = 1.2
    public static let tooltipGap: CGFloat = 8.0

    public private(set) var isDocked: Bool = false
    public private(set) var dockedEdge: ShelfDockEdge?
    public private(set) var undockedFrame: CGRect?

    public var snapToScreenEdge: Bool = true
    public var autoRetractDockedShelves: Bool = false
    public var isHeadlessOverride: Bool?

    public var onRequestExpandFromDock: (() -> Void)?
    public var onRequestAutoRetract: ((ShelfDockEdge) -> Void)?
    public var onDragHoverExpand: (() -> Void)?
    public var onDropOntoDockedTab: ((_ payloads: [ShelfItemPayload], _ promises: [NSFilePromiseReceiver]) -> Void)?

    private var edgeDwellCandidate: ShelfDockEdge?
    private var edgeDwellStartTimestamp: TimeInterval?

    nonisolated(unsafe) private var autoRetractTimer: Timer?
    private var lastAutoRetractEdge: ShelfDockEdge?
    private var tooltipPanel: NSPanel?
    private weak var activeTabView: ShelfDockedTabView?

    private var isHeadless: Bool {
        if let override = isHeadlessOverride {
            return override
        }
        return HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    public override init() {
        super.init()
    }

    deinit {
        autoRetractTimer?.invalidate()
        autoRetractTimer = nil
    }

    // MARK: - Geometry & Multi-Monitor Edge Math (P1-05)

    /// Returns the nearest outer screen edge if `panelFrame` lies within `edgeThreshold` of an outer edge.
    /// Interior multi-monitor bridges are strictly ignored via `ShelfPositioner.isOuterScreenEdge`.
    public func candidateAutoDockEdge(
        for panelFrame: CGRect,
        on screenFrame: CGRect,
        allScreenFrames: [CGRect],
        edgeThreshold: CGFloat = ShelfDockController.edgeSnapThreshold
    ) -> ShelfDockEdge? {
        guard snapToScreenEdge else { return nil }

        let distLeft = panelFrame.minX - screenFrame.minX
        let distRight = screenFrame.maxX - panelFrame.maxX

        if distLeft <= edgeThreshold && distLeft <= distRight {
            if ShelfPositioner.isOuterScreenEdge(
                .left,
                of: screenFrame,
                atY: panelFrame.midY,
                allScreenFrames: allScreenFrames
            ) {
                return .left
            }
        }

        if distRight <= edgeThreshold {
            if ShelfPositioner.isOuterScreenEdge(
                .right,
                of: screenFrame,
                atY: panelFrame.midY,
                allScreenFrames: allScreenFrames
            ) {
                return .right
            }
        }

        return nil
    }

    /// Evaluates continuous drag-move samples with dwell hysteresis (`>= 120ms` within `<= 12pt` of outer edge).
    /// Returns a `ShelfDockEdge` once dwell criteria are met, or `nil` otherwise.
    public func evaluateDragMove(
        panelFrame: CGRect,
        screenFrame: CGRect,
        allScreenFrames: [CGRect],
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> ShelfDockEdge? {
        guard snapToScreenEdge, !isDocked else {
            resetEdgeDwell()
            return nil
        }

        guard let candidate = candidateAutoDockEdge(
            for: panelFrame,
            on: screenFrame,
            allScreenFrames: allScreenFrames
        ) else {
            resetEdgeDwell()
            return nil
        }

        if edgeDwellCandidate != candidate {
            edgeDwellCandidate = candidate
            edgeDwellStartTimestamp = now
            return nil
        }

        guard let start = edgeDwellStartTimestamp else {
            edgeDwellStartTimestamp = now
            return nil
        }

        if now - start >= Self.edgeDwellDuration {
            resetEdgeDwell()
            return candidate
        }
        return nil
    }

    public func resetEdgeDwell() {
        edgeDwellCandidate = nil
        edgeDwellStartTimestamp = nil
    }

    /// Chooses the nearest edge (`.left` or `.right`) for manual `⇧D` docking.
    public static func nearestEdge(for panelFrame: CGRect, in screenFrame: CGRect) -> ShelfDockEdge {
        let distLeft = abs(panelFrame.minX - screenFrame.minX)
        let distRight = abs(screenFrame.maxX - panelFrame.maxX)
        return distLeft <= distRight ? .left : .right
    }

    /// Computes flush vertical edge tab frame anchored to `safeVisibleFrame.minX` or `safeVisibleFrame.maxX`.
    public static func computeDockedFrame(
        edge: ShelfDockEdge,
        anchorMidY: CGFloat,
        safeVisibleFrame: CGRect,
        tabSize: CGSize = ShelfAppearance.dockedTabSize
    ) -> CGRect {
        let x: CGFloat
        switch edge {
        case .left:
            x = safeVisibleFrame.minX
        case .right:
            x = safeVisibleFrame.maxX - tabSize.width
        }

        let insetY: CGFloat = 12.0
        let minY = safeVisibleFrame.minY + insetY
        let maxY = max(minY, safeVisibleFrame.maxY - tabSize.height - insetY)
        let rawY = anchorMidY - tabSize.height * 0.5
        let clampedY = min(max(rawY, minY), maxY)
        return CGRect(x: x, y: clampedY, width: tabSize.width, height: tabSize.height)
    }

    // MARK: - Dock State Bookkeeping

    public func markDocked(edge: ShelfDockEdge, previousFrame: CGRect) {
        cancelAutoRetract()
        resetEdgeDwell()
        if !isDocked {
            undockedFrame = previousFrame
        }
        isDocked = true
        dockedEdge = edge
        lastAutoRetractEdge = edge
    }

    public func markUndocked() -> CGRect? {
        hideTooltip()
        resetEdgeDwell()
        isDocked = false
        dockedEdge = nil
        let saved = undockedFrame
        undockedFrame = nil
        return saved
    }

    public func updateUndockedFrameIfNeeded(_ frame: CGRect) {
        if !isDocked {
            undockedFrame = frame
        }
    }

    // MARK: - Auto-Retraction Timer

    public func scheduleAutoRetractIfEligible(
        edge: ShelfDockEdge? = nil,
        isPinned: Bool,
        isDragging: Bool,
        hasOpenPopover: Bool
    ) {
        cancelAutoRetract()
        guard autoRetractDockedShelves, !isDocked, !isPinned, !isDragging, !hasOpenPopover else {
            return
        }
        guard let targetEdge = edge ?? lastAutoRetractEdge else { return }
        lastAutoRetractEdge = targetEdge

        let timer = Timer(timeInterval: Self.autoRetractIdleDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isDocked, self.autoRetractDockedShelves else { return }
                self.autoRetractTimer = nil
                self.onRequestAutoRetract?(targetEdge)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoRetractTimer = timer
    }

    public func cancelAutoRetract() {
        autoRetractTimer?.invalidate()
        autoRetractTimer = nil
    }

    // MARK: - Docked Edge Tab & Hover Tooltip Views (Also Usable for Visual QA!)

    public func makeDockedTabView(store: ShelfStore, edge: ShelfDockEdge) -> NSView {
        let tabView = ShelfDockedTabView(
            store: store,
            edge: edge,
            onClicked: { [weak self] in
                self?.hideTooltip()
                self?.onRequestExpandFromDock?()
            },
            onHoverChanged: { [weak self, weak store] hovering, tabFrameInScreen, ownerLevel in
                guard let self, let store else { return }
                if hovering {
                    self.showTooltipIfAllowed(
                        for: store,
                        edge: edge,
                        tabFrameInScreen: tabFrameInScreen,
                        ownerLevel: ownerLevel
                    )
                } else {
                    self.hideTooltip()
                }
            },
            onDragHoverExpand: { [weak self] in
                self?.hideTooltip()
                self?.onDragHoverExpand?()
            },
            onDropOntoTab: { [weak self] payloads, promises in
                self?.hideTooltip()
                self?.onDropOntoDockedTab?(payloads, promises)
            }
        )
        activeTabView = tabView
        return tabView
    }

    public func refreshActiveTabView(store: ShelfStore) {
        activeTabView?.update(from: store)
    }

    /// Builds a crisp floating tooltip pill (`height: 30 pt`, `cornerRadius: 10 pt`) for live hover or Visual QA.
    public func makeTooltipPillView(
        title: String,
        subtitle: String? = nil,
        shelfColor: ShelfColor = .neutral
    ) -> NSView {
        ShelfDockedTooltipPillView(title: title, subtitle: subtitle, shelfColor: shelfColor)
    }

    private func showTooltipIfAllowed(
        for store: ShelfStore,
        edge: ShelfDockEdge,
        tabFrameInScreen: CGRect,
        ownerLevel: NSWindow.Level
    ) {
        guard !isHeadless else { return }

        let subtitle: String?
        if store.items.isEmpty {
            subtitle = "Empty"
        } else if store.totalFileSizeBytes > 0 {
            let sizeText = ByteCountFormatter.string(fromByteCount: store.totalFileSizeBytes, countStyle: .file)
            subtitle = "\(store.items.count) · \(sizeText)"
        } else {
            subtitle = "\(store.items.count) \(store.items.count == 1 ? "item" : "items")"
        }

        let pillView = makeTooltipPillView(title: store.displayTitle, subtitle: subtitle, shelfColor: store.color)
        pillView.layoutSubtreeIfNeeded()
        let fitting = pillView.fittingSize
        let width = min(max(fitting.width, 80), 210)
        let height: CGFloat = 30.0

        let originX: CGFloat
        switch edge {
        case .left:
            originX = tabFrameInScreen.maxX + Self.tooltipGap
        case .right:
            originX = tabFrameInScreen.minX - Self.tooltipGap - width
        }
        let originY = tabFrameInScreen.midY - height * 0.5
        let frame = NSRect(x: originX, y: originY, width: width, height: height)

        let panel: NSPanel
        if let existing = tooltipPanel {
            panel = existing
            panel.setFrame(frame, display: true)
        } else {
            panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            tooltipPanel = panel
        }

        panel.level = NSWindow.Level(rawValue: min(NSWindow.Level.popUpMenu.rawValue - 1, ownerLevel.rawValue + 1))
        pillView.frame = NSRect(origin: .zero, size: frame.size)
        pillView.autoresizingMask = [.width, .height]
        panel.contentView = pillView
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()
    }

    public func hideTooltip() {
        guard let panel = tooltipPanel else { return }
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
        tooltipPanel = nil
    }

    public func teardown() {
        cancelAutoRetract()
        resetEdgeDwell()
        hideTooltip()
        activeTabView?.prepareForClose()
        activeTabView = nil
        onRequestExpandFromDock = nil
        onRequestAutoRetract = nil
        onDragHoverExpand = nil
        onDropOntoDockedTab = nil
    }
}

// MARK: - Flush Vertical Docked Tab View (26×112 pt)

@MainActor
public final class ShelfDockedTabView: NSView {
    public let surfaceView: ShelfSurfaceView
    public let edge: ShelfDockEdge

    private let colorStripe = NonHitTestingView()
    private let badgeLabel = PassThroughTextField(frame: .zero)
    private let gripStack = PassThroughStackView(frame: .zero)
    private let chevronView = PassThroughImageView(frame: .zero)

    private var onClicked: (() -> Void)?
    private var onHoverChanged: ((_ hovering: Bool, _ screenFrame: CGRect, _ level: NSWindow.Level) -> Void)?
    private var onDragHoverExpand: (() -> Void)?
    private var onDropOntoTab: ((_ payloads: [ShelfItemPayload], _ promises: [NSFilePromiseReceiver]) -> Void)?

    private let storeID: ShelfID
    private var shelfColor: ShelfColor
    private var itemCount: Int
    private var trackingAreaRef: NSTrackingArea?
    nonisolated(unsafe) private var hoverDwellTimer: Timer?
    nonisolated(unsafe) private var dragExpandTimer: Timer?
    private var isHovered: Bool = false

    private static let acceptedTypes: [NSPasteboard.PasteboardType] = {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL, .URL, .png, .tiff, .rtf, .string,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            NSPasteboard.PasteboardType("com.compuserve.gif"),
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
        ]
        types.append(contentsOf: NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
        return types
    }()

    public init(
        store: ShelfStore,
        edge: ShelfDockEdge,
        onClicked: (() -> Void)? = nil,
        onHoverChanged: ((_ hovering: Bool, _ screenFrame: CGRect, _ level: NSWindow.Level) -> Void)? = nil,
        onDragHoverExpand: (() -> Void)? = nil,
        onDropOntoTab: ((_ payloads: [ShelfItemPayload], _ promises: [NSFilePromiseReceiver]) -> Void)? = nil
    ) {
        self.edge = edge
        self.storeID = store.id
        self.shelfColor = store.color
        self.itemCount = store.items.count
        self.onClicked = onClicked
        self.onHoverChanged = onHoverChanged
        self.onDragHoverExpand = onDragHoverExpand
        self.onDropOntoTab = onDropOntoTab
        self.surfaceView = ShelfSurfaceView(cornerRadius: ShelfAppearance.dockedCornerRadius, shelfColor: store.color)
        super.init(frame: NSRect(origin: .zero, size: ShelfAppearance.dockedTabSize))
        setupUI()
        update(from: store)
        registerForDraggedTypes(Self.acceptedTypes)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        hoverDwellTimer?.invalidate()
        dragExpandTimer?.invalidate()
    }

    override public var mouseDownCanMoveWindow: Bool { false }

    public func update(from store: ShelfStore) {
        shelfColor = store.color
        itemCount = store.items.count
        surfaceView.shelfColor = store.color
        surfaceView.maskedEdge = edge

        if itemCount > 0 {
            badgeLabel.stringValue = itemCount > 99 ? "99+" : "\(itemCount)"
            badgeLabel.isHidden = false
        } else {
            badgeLabel.stringValue = ""
            badgeLabel.isHidden = true
        }

        let sideText = edge == .left ? "left" : "right"
        setAccessibilityRole(.button)
        setAccessibilityLabel("Docked shelf \(store.displayTitle), \(itemCount) items on \(sideText) edge")
        toolTip = "\(store.displayTitle) — Click to expand"
        applyDynamicColors()
    }

    public func prepareForClose() {
        hoverDwellTimer?.invalidate()
        hoverDwellTimer = nil
        dragExpandTimer?.invalidate()
        dragExpandTimer = nil
        onClicked = nil
        onHoverChanged = nil
        onDragHoverExpand = nil
        onDropOntoTab = nil
        surfaceView.teardown()
        unregisterDraggedTypes()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicColors()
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

    override public func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        hoverDwellTimer?.invalidate()
        let timer = Timer(timeInterval: 0.16, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isHovered, let window = self.window else { return }
                self.onHoverChanged?(true, window.frame, window.level)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hoverDwellTimer = timer
    }

    override public func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        hoverDwellTimer?.invalidate()
        hoverDwellTimer = nil
        if let window {
            onHoverChanged?(false, window.frame, window.level)
        }
    }

    override public func mouseDown(with event: NSEvent) {
        onClicked?()
    }

    // MARK: - Drag Destination on Docked Tab

    private func isSelfDrop(_ sender: any NSDraggingInfo) -> Bool {
        if let source = sender.draggingSource as? any ShelfDraggingSource, source.sourceShelfID == storeID {
            return true
        }
        if let sourceView = sender.draggingSource as? NSView,
           let myWindow = self.window,
           sourceView.window === myWindow {
            return true
        }
        if PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard) == storeID {
            return true
        }
        return false
    }

    private func isOtherShelfDrop(_ sender: any NSDraggingInfo) -> Bool {
        if let source = sender.draggingSource as? any ShelfDraggingSource, source.sourceShelfID != storeID {
            return true
        }
        if let pbShelfID = PasteboardCodec.readSourceShelfID(from: sender.draggingPasteboard), pbShelfID != storeID {
            return true
        }
        return false
    }

    override public func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isSelfDrop(sender),
              sender.draggingPasteboard.availableType(from: Self.acceptedTypes) != nil else {
            return []
        }
        surfaceView.isDropTargeted = true
        ShelfFeedback.perform(.dragEntered)

        dragExpandTimer?.invalidate()
        let timer = Timer(timeInterval: 0.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onDragHoverExpand?()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        dragExpandTimer = timer
        if isOtherShelfDrop(sender) {
            return NSEvent.modifierFlags.contains(.option) ? .copy : .move
        }
        return .copy
    }

    override public func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isSelfDrop(sender),
              sender.draggingPasteboard.availableType(from: Self.acceptedTypes) != nil else {
            return []
        }
        if isOtherShelfDrop(sender) {
            return NSEvent.modifierFlags.contains(.option) ? .copy : .move
        }
        return .copy
    }

    override public func draggingExited(_ sender: (any NSDraggingInfo)?) {
        surfaceView.isDropTargeted = false
        dragExpandTimer?.invalidate()
        dragExpandTimer = nil
    }

    override public func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        surfaceView.isDropTargeted = false
        dragExpandTimer?.invalidate()
        dragExpandTimer = nil

        guard !isSelfDrop(sender) else { return false }

        let payloads = PasteboardCodec.readPayloads(from: sender.draggingPasteboard)
        let hasDirectFilePayloads = payloads.contains {
            if case .file = $0 { return true }
            return false
        }

        // Never route inter-shelf QuickShelfImagePromiseProvider drops through ingestFilePromises
        let promises: [NSFilePromiseReceiver]
        if !isOtherShelfDrop(sender) && !hasDirectFilePayloads {
            promises = (sender.draggingPasteboard.readObjects(
                forClasses: [NSFilePromiseReceiver.self],
                options: nil
            ) as? [NSFilePromiseReceiver]) ?? []
        } else {
            promises = []
        }

        guard !payloads.isEmpty || !promises.isEmpty else { return false }
        onDropOntoTab?(payloads, promises)
        return true
    }

    // MARK: - Layout

    private func setupUI() {
        wantsLayer = true

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        surfaceView.maskedEdge = edge
        addSubview(surfaceView)

        colorStripe.translatesAutoresizingMaskIntoConstraints = false
        colorStripe.wantsLayer = true
        colorStripe.layer?.cornerRadius = 0.0

        badgeLabel.translatesAutoresizingMaskIntoConstraints = false
        badgeLabel.isEditable = false
        badgeLabel.isSelectable = false
        badgeLabel.isBezeled = false
        badgeLabel.isBordered = false
        badgeLabel.drawsBackground = false
        badgeLabel.alignment = .center
        badgeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        badgeLabel.wantsLayer = true
        badgeLabel.layer?.cornerRadius = 8.5
        badgeLabel.layer?.masksToBounds = true

        chevronView.translatesAutoresizingMaskIntoConstraints = false
        let chevronName = edge == .left ? "chevron.right" : "chevron.left"
        chevronView.image = NSImage(systemSymbolName: chevronName, accessibilityDescription: "Expand shelf")
        chevronView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronView.contentTintColor = .secondaryLabelColor

        gripStack.translatesAutoresizingMaskIntoConstraints = false
        gripStack.orientation = .vertical
        gripStack.alignment = .centerX
        gripStack.spacing = 3
        for _ in 0..<3 {
            let dot = NonHitTestingView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 1.5
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 3),
                dot.heightAnchor.constraint(equalToConstant: 3)
            ])
            gripStack.addArrangedSubview(dot)
        }

        let container = surfaceView.contentContainer
        container.addSubview(colorStripe)
        container.addSubview(badgeLabel)
        container.addSubview(gripStack)
        container.addSubview(chevronView)

        let stripeAnchor: NSLayoutConstraint
        let inboardOffsetX: CGFloat
        if edge == .left {
            stripeAnchor = colorStripe.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 0)
            inboardOffsetX = 1.5
        } else {
            stripeAnchor = colorStripe.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: 0)
            inboardOffsetX = -1.5
        }

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),

            stripeAnchor,
            colorStripe.topAnchor.constraint(equalTo: container.topAnchor),
            colorStripe.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            colorStripe.widthAnchor.constraint(equalToConstant: 3),

            badgeLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            badgeLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor, constant: inboardOffsetX),
            badgeLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 17),
            badgeLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 19),
            badgeLabel.heightAnchor.constraint(equalToConstant: 17),

            gripStack.centerXAnchor.constraint(equalTo: container.centerXAnchor, constant: inboardOffsetX),
            gripStack.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            chevronView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            chevronView.centerXAnchor.constraint(equalTo: container.centerXAnchor, constant: inboardOffsetX),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 10)
        ])

        applyDynamicColors()
    }

    private func applyDynamicColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let stripeColor: NSColor = shelfColor == .neutral
                ? NSColor.controlAccentColor.withAlphaComponent(0.75)
                : ShelfColorPalette.accentColor(for: shelfColor)
            colorStripe.layer?.backgroundColor = stripeColor.cgColor

            badgeLabel.layer?.backgroundColor = ShelfColorPalette.badgeBackgroundColor(for: shelfColor).cgColor
            badgeLabel.textColor = ShelfColorPalette.badgeForegroundColor(for: shelfColor)

            let dotColor = ShelfColorPalette.grabberColor(for: shelfColor, appearance: effectiveAppearance)
            for view in gripStack.arrangedSubviews {
                view.layer?.backgroundColor = dotColor.cgColor
            }
        }
    }
}

// MARK: - Docked Hover Tooltip Pill View

@MainActor
public final class ShelfDockedTooltipPillView: NSView {
    public let surfaceView: ShelfSurfaceView
    private let dotView = NonHitTestingView()
    private let titleLabel = PassThroughTextField(frame: .zero)
    private let subtitleLabel = PassThroughTextField(frame: .zero)
    private let shelfColor: ShelfColor

    public init(title: String, subtitle: String? = nil, shelfColor: ShelfColor = .neutral) {
        self.shelfColor = shelfColor
        self.surfaceView = ShelfSurfaceView(cornerRadius: 10, shelfColor: shelfColor)
        super.init(frame: NSRect(x: 0, y: 0, width: 150, height: 30))
        setupUI(title: title, subtitle: subtitle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override public var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 30.0)
    }

    private func setupUI(title: String, subtitle: String?) {
        wantsLayer = true

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceView)

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3.5

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBezeled = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.maximumNumberOfLines = 1
        titleLabel.stringValue = title

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.isEditable = false
        subtitleLabel.isSelectable = false
        subtitleLabel.isBezeled = false
        subtitleLabel.isBordered = false
        subtitleLabel.drawsBackground = false
        subtitleLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.maximumNumberOfLines = 1
        subtitleLabel.stringValue = subtitle ?? ""
        subtitleLabel.isHidden = (subtitle == nil || subtitle?.isEmpty == true)

        let stack = PassThroughStackView(frame: .zero)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.addArrangedSubview(dotView)
        stack.addArrangedSubview(titleLabel)
        if !subtitleLabel.isHidden {
            stack.addArrangedSubview(subtitleLabel)
        }

        let container = surfaceView.contentContainer
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),

            dotView.widthAnchor.constraint(equalToConstant: 7),
            dotView.heightAnchor.constraint(equalToConstant: 7),

            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        applyColors()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let dotColor = shelfColor == .neutral
                ? NSColor.controlAccentColor
                : ShelfColorPalette.accentColor(for: shelfColor)
            dotView.layer?.backgroundColor = dotColor.cgColor
        }
    }
}
