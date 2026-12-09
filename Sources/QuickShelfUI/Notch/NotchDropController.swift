import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import QuickShelfCore

internal struct NotchScreenMetrics: Sendable, Equatable {
    let screenFrame: CGRect
    let visibleFrame: CGRect
    let safeAreaTop: CGFloat
    let auxiliaryTopLeftArea: CGRect?
    let auxiliaryTopRightArea: CGRect?
}

@MainActor
public final class NotchDropController {
    public var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                setDragActive(false)
            }
        }
    }

    public var allowTopEdgeFallback: Bool = true {
        didSet {
            if allowTopEdgeFallback != oldValue {
                refreshScreens()
            }
        }
    }

    public private(set) var isArmed: Bool = false
    public private(set) var activeGeometries: [NotchScreenGeometry] = []

    public var onDropPayloads: (@MainActor (_ payloads: [ShelfItemPayload], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void)?
    public var onDropFilePromises: (@MainActor (_ receivers: [NSFilePromiseReceiver], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void)?

    /// Convenience alias forwarding to `onDropFilePromises`.
    public var onDropPromises: (@MainActor (_ receivers: [NSFilePromiseReceiver], _ anchorPoint: CGPoint, _ visibleFrame: CGRect) -> Void)? {
        get { onDropFilePromises }
        set { onDropFilePromises = newValue }
    }

    private let explicitHeadless: Bool
    private var lastRequestedDragActive = false
    nonisolated(unsafe) private var zones: [NotchZoneHost] = []

    /// Optional test override supplying synthetic screen metrics instead of `NSScreen.screens`.
    internal var screenMetricsProvider: (() -> [NotchScreenMetrics])?

    private var isHeadlessMode: Bool {
        explicitHeadless
            || HeadlessRuntime.isHeadless()
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    public init(isHeadless: Bool = false) {
        self.explicitHeadless = isHeadless
        refreshScreens()
    }

    deinit {
        let remaining = zones
        zones.removeAll()
        if !remaining.isEmpty && Thread.isMainThread {
            MainActor.assumeIsolated {
                for zone in remaining {
                    zone.teardown()
                }
            }
        }
    }

    /// Recomputes Notch & fallback drop zones for the current display configuration.
    /// Call on `NSApplication.didChangeScreenParametersNotification` and `NSWorkspace.didWakeNotification`.
    public func refreshScreens() {
        let wasArmed = isArmed
        destroyZones()

        let metrics: [NotchScreenMetrics]
        if let provider = screenMetricsProvider {
            metrics = provider()
        } else {
            metrics = NSScreen.screens.map { screen in
                NotchScreenMetrics(
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    safeAreaTop: screen.safeAreaInsets.top,
                    auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
                    auxiliaryTopRightArea: screen.auxiliaryTopRightArea
                )
            }
        }

        let computed = metrics.compactMap { m in
            NotchScreenGeometry.compute(
                screenFrame: m.screenFrame,
                visibleFrame: m.visibleFrame,
                safeAreaTop: m.safeAreaTop,
                auxiliaryTopLeftArea: m.auxiliaryTopLeftArea,
                auxiliaryTopRightArea: m.auxiliaryTopRightArea,
                allowTopEdgeFallback: allowTopEdgeFallback
            )
        }
        activeGeometries = computed

        for geometry in computed {
            let zone = NotchZoneHost(
                geometry: geometry,
                isHeadless: isHeadlessMode,
                onDropPayloads: { [weak self] payloads, anchorPoint, safeVisibleFrame in
                    self?.handleZoneDroppedPayloads(payloads, anchorPoint: anchorPoint, visibleFrame: safeVisibleFrame)
                },
                onDropFilePromises: { [weak self] receivers, anchorPoint, safeVisibleFrame in
                    self?.handleZoneDroppedPromises(receivers, anchorPoint: anchorPoint, visibleFrame: safeVisibleFrame)
                }
            )
            zones.append(zone)
        }

        if wasArmed && isEnabled && !zones.isEmpty {
            armAllZones()
        } else {
            isArmed = false
        }
    }

    /// Alias for `refreshScreens()` supporting display/wake recovery hooks.
    public func recalculateForCurrentScreens() {
        refreshScreens()
    }

    /// Dynamically arms the Notch drop overlay ONLY while an active system drag is in progress
    /// (`level = .statusBar + 1`, `ignoresMouseEvents = false`), and immediately disarms
    /// (`ignoresMouseEvents = true`, hidden) when idle so the menu bar & camera area are NEVER blocked (P1-04).
    public func setDragActive(_ active: Bool) {
        lastRequestedDragActive = active
        let shouldArm = active && isEnabled

        if shouldArm {
            if zones.isEmpty && activeGeometries.isEmpty && screenMetricsProvider == nil {
                refreshScreens()
            }
            guard !zones.isEmpty else {
                isArmed = false
                return
            }
            armAllZones()
        } else {
            disarmAllZones()
        }
    }

    public func teardown() {
        lastRequestedDragActive = false
        isArmed = false
        destroyZones()
        activeGeometries.removeAll()
    }

    /// Builds a standalone Notch drop-pill view for offscreen Visual QA snapshots (zero window ordering).
    public static func makePreviewPillView(
        width: CGFloat = 256,
        height: CGFloat = 74,
        isHovered: Bool = true
    ) -> NSView {
        let view = NotchDropPillView(
            frame: NSRect(x: 0, y: 0, width: width, height: height),
            isHeadless: true
        )
        view.setHoverState(isHovered, animated: false)
        view.layoutSubtreeIfNeeded()
        return view
    }

    // MARK: - Testing Accessors

    internal var zoneCountForTesting: Int {
        zones.count
    }

    internal func zonePanelForTesting(at index: Int) -> NSPanel? {
        guard zones.indices.contains(index) else { return nil }
        return zones[index].panel
    }

    internal func zoneDropViewForTesting(at index: Int) -> NSView? {
        guard zones.indices.contains(index) else { return nil }
        return zones[index].pillView
    }

    internal func isZoneExpandedForTesting(at index: Int) -> Bool {
        guard zones.indices.contains(index) else { return false }
        return zones[index].isExpanded
    }

    internal func zonePillAnchorPointForTesting(at index: Int) -> CGPoint? {
        guard zones.indices.contains(index) else { return nil }
        return zones[index].pillView.pillContainerAnchorPointForTesting
    }

    internal func zoneGlowRimPathForTesting(at index: Int) -> CGPath? {
        guard zones.indices.contains(index) else { return nil }
        return zones[index].pillView.glowRimPathForTesting
    }

    // MARK: - Private Zone Management

    private func armAllZones() {
        isArmed = true
        let headless = isHeadlessMode
        for zone in zones {
            zone.arm(isHeadless: headless)
        }
    }

    private func disarmAllZones() {
        isArmed = false
        for zone in zones {
            zone.disarm()
        }
    }

    private func destroyZones() {
        let existing = zones
        zones.removeAll()
        for zone in existing {
            zone.teardown()
        }
    }

    private func handleZoneDroppedPayloads(
        _ payloads: [ShelfItemPayload],
        anchorPoint: CGPoint,
        visibleFrame: CGRect
    ) {
        disarmAllZones()
        onDropPayloads?(payloads, anchorPoint, visibleFrame)
    }

    private func handleZoneDroppedPromises(
        _ receivers: [NSFilePromiseReceiver],
        anchorPoint: CGPoint,
        visibleFrame: CGRect
    ) {
        disarmAllZones()
        onDropFilePromises?(receivers, anchorPoint, visibleFrame)
    }
}

// MARK: - Notch Zone Host

@MainActor
private final class NotchZoneHost {
    let geometry: NotchScreenGeometry
    let panel: NotchDropPanel
    let pillView: NotchDropPillView
    private(set) var isExpanded: Bool = false

    private var animationGeneration: UInt64 = 0
    private var isHeadless: Bool
    private var isTornDown = false

    init(
        geometry: NotchScreenGeometry,
        isHeadless: Bool,
        onDropPayloads: @escaping @MainActor ([ShelfItemPayload], CGPoint, CGRect) -> Void,
        onDropFilePromises: @escaping @MainActor ([NSFilePromiseReceiver], CGPoint, CGRect) -> Void
    ) {
        self.geometry = geometry
        self.isHeadless = isHeadless
        self.panel = NotchDropPanel(contentRect: geometry.dropZoneRect)
        self.pillView = NotchDropPillView(
            frame: NSRect(origin: .zero, size: geometry.dropZoneRect.size),
            isHeadless: isHeadless
        )

        pillView.autoresizingMask = [.width, .height]
        panel.contentView = pillView

        pillView.onHoverChanged = { [weak self] hovering in
            self?.setExpanded(hovering)
        }
        pillView.onPayloadsDropped = { [weak self] payloads in
            guard let self, !self.isTornDown else { return }
            self.setExpanded(false)
            onDropPayloads(payloads, self.geometry.shelfAnchorPoint(), self.geometry.safeVisibleFrame)
        }
        pillView.onPromisesDropped = { [weak self] receivers in
            guard let self, !self.isTornDown else { return }
            self.setExpanded(false)
            onDropFilePromises(receivers, self.geometry.shelfAnchorPoint(), self.geometry.safeVisibleFrame)
        }

        disarm()
    }

    func arm(isHeadless: Bool) {
        guard !isTornDown else { return }
        self.isHeadless = isHeadless
        animationGeneration &+= 1
        isExpanded = false

        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.setFrame(geometry.dropZoneRect, display: false)
        panel.ignoresMouseEvents = false
        pillView.setHoverState(false, animated: false)

        // P0-14: NEVER order windows on-screen in headless test mode!
        if !isHeadless {
            panel.alphaValue = 1.0
            panel.orderFrontRegardless()
        } else {
            panel.alphaValue = 0.0
        }
    }

    func disarm() {
        guard !isTornDown else { return }
        animationGeneration &+= 1
        isExpanded = false

        pillView.setHoverState(false, animated: false)
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0.0
        panel.setFrame(geometry.dropZoneRect, display: false)
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        animationGeneration &+= 1
        isExpanded = false

        pillView.onHoverChanged = nil
        pillView.onPayloadsDropped = nil
        pillView.onPromisesDropped = nil
        pillView.prepareForTeardown()

        ShelfMotion.cancelWindowFrameAnimation(for: panel)
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    private func setExpanded(_ expanded: Bool) {
        guard !isTornDown, isExpanded != expanded else { return }
        isExpanded = expanded
        animationGeneration &+= 1
        let targetFrame = expanded ? geometry.expandedDropRect : geometry.dropZoneRect
        let shouldAnimate = !isHeadless && !ShelfMotion.reduceMotion

        if expanded && !isHeadless {
            ShelfFeedback.perform(.dragEntered)
        }

        if shouldAnimate {
            let duration: TimeInterval = expanded ? 0.22 : 0.17
            ShelfMotion.animateWindowFrame(panel, to: targetFrame, duration: duration, dampingFraction: 0.88)
            pillView.setHoverState(expanded, animated: true)
        } else {
            ShelfMotion.cancelWindowFrameAnimation(for: panel)
            panel.setFrame(targetFrame, display: !isHeadless)
            pillView.setHoverState(expanded, animated: false)
        }
    }
}

// MARK: - Notch Drop Panel

@MainActor
private final class NotchDropPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        ignoresMouseEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - Notch Drop Pill View

@MainActor
private final class NotchDropPillView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onPayloadsDropped: (([ShelfItemPayload]) -> Void)?
    var onPromisesDropped: (([NSFilePromiseReceiver]) -> Void)?

    private let isHeadless: Bool
    private var isHovered: Bool = false

    private let pillContainerLayer = CALayer()
    private let outerGlowLayer = CAShapeLayer()
    private let pillFillLayer = CAShapeLayer()
    private let glowRimLayer = CAShapeLayer()
    private let contentStack = NSStackView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "Drop to Shelf")

    private static let supportedDragTypes: [NSPasteboard.PasteboardType] = {
        var types: [NSPasteboard.PasteboardType] = [
            .fileURL,
            NSPasteboard.PasteboardType("NSFilenamesPboardType"),
            .URL,
            NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType"),
            .png,
            .tiff,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            NSPasteboard.PasteboardType("com.compuserve.gif"),
            .rtf,
            .string
        ]
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            let pbType = NSPasteboard.PasteboardType(promiseType)
            if !types.contains(pbType) {
                types.append(pbType)
            }
        }
        return types
    }()

    init(frame frameRect: NSRect, isHeadless: Bool) {
        self.isHeadless = isHeadless
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        setupLayers()
        setupContent()
        registerForDraggedTypes(Self.supportedDragTypes)
        applyColorsForCurrentAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        updatePillPaths()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColorsForCurrentAppearance()
    }

    func setHoverState(_ hovered: Bool, animated: Bool) {
        isHovered = hovered
        updatePillPaths()
        applyColorsForCurrentAppearance()

        let shouldAnimate = animated
            && !isHeadless
            && !ShelfMotion.reduceMotion

        if shouldAnimate {
            contentStack.wantsLayer = true
            let targetOpacity: Float = hovered ? 1.0 : 0.0
            if let stackLayer = contentStack.layer {
                let fade = ShelfMotion.makeBasic(
                    keyPath: "opacity",
                    duration: hovered ? 0.16 : 0.11,
                    timingFunction: CAMediaTimingFunction(name: .easeOut)
                )
                fade.fromValue = stackLayer.presentation()?.opacity ?? stackLayer.opacity
                fade.toValue = targetOpacity
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                contentStack.alphaValue = CGFloat(targetOpacity)
                stackLayer.opacity = targetOpacity
                stackLayer.add(fade, forKey: "notchContentFade")
                CATransaction.commit()
            } else {
                contentStack.alphaValue = CGFloat(targetOpacity)
            }

            if hovered {
                if bounds.width > 0 && bounds.height > 0 {
                    let spring = ShelfMotion.makeSpring(
                        keyPath: "transform.scale",
                        mass: 1.0,
                        stiffness: 380.0,
                        damping: 24.0
                    )
                    spring.fromValue = 0.96
                    spring.toValue = 1.0
                    pillContainerLayer.add(spring, forKey: "notchHoverSpring")
                }

                let pulse = ShelfMotion.makeBasic(
                    keyPath: "opacity",
                    duration: 0.9,
                    timingFunction: CAMediaTimingFunction(name: .easeInEaseOut),
                    ambient: true
                )
                pulse.fromValue = 0.55
                pulse.toValue = 0.98
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                glowRimLayer.add(pulse, forKey: "notchGlowPulse")
                outerGlowLayer.add(pulse, forKey: "notchGlowPulse")
            } else {
                pillContainerLayer.removeAnimation(forKey: "notchHoverSpring")
                glowRimLayer.removeAnimation(forKey: "notchGlowPulse")
                outerGlowLayer.removeAnimation(forKey: "notchGlowPulse")
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                glowRimLayer.opacity = 0.65
                outerGlowLayer.opacity = 0.55
                CATransaction.commit()
            }
        } else {
            pillContainerLayer.removeAllAnimations()
            pillFillLayer.removeAllAnimations()
            glowRimLayer.removeAllAnimations()
            outerGlowLayer.removeAllAnimations()
            contentStack.alphaValue = hovered ? 1.0 : 0.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            glowRimLayer.opacity = hovered ? 1.0 : 0.65
            outerGlowLayer.opacity = hovered ? 0.95 : 0.45
            CATransaction.commit()
        }
    }

    func prepareForTeardown() {
        pillContainerLayer.removeAllAnimations()
        outerGlowLayer.removeAllAnimations()
        pillFillLayer.removeAllAnimations()
        glowRimLayer.removeAllAnimations()
        layer?.removeAllAnimations()
        unregisterDraggedTypes()
    }

    // MARK: - NSDraggingDestination

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalShelfDrag(sender),
              canAcceptDrag(from: sender.draggingPasteboard) else {
            return []
        }
        onHoverChanged?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard !isInternalShelfDrag(sender),
              canAcceptDrag(from: sender.draggingPasteboard) else {
            return []
        }
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onHoverChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onHoverChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !isInternalShelfDrag(sender) else {
            onHoverChanged?(false)
            return false
        }

        let pasteboard = sender.draggingPasteboard
        let payloads = PasteboardCodec.readPayloads(from: pasteboard)
        let hasRealFiles = payloads.contains(where: { payload in
            if case .file = payload { return true }
            return false
        })
        let receivers = (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []

        if !hasRealFiles && !receivers.isEmpty && onPromisesDropped != nil {
            if !isHeadless {
                ShelfFeedback.perform(.itemDropped)
            }
            onPromisesDropped?(receivers)
            return true
        }

        if !payloads.isEmpty {
            if !isHeadless {
                ShelfFeedback.perform(.itemDropped)
            }
            onPayloadsDropped?(payloads)
            return true
        }

        if !receivers.isEmpty {
            if !isHeadless {
                ShelfFeedback.perform(.itemDropped)
            }
            onPromisesDropped?(receivers)
            return true
        }

        onHoverChanged?(false)
        return false
    }

    // MARK: - Private Setup & Rendering

    private func isInternalShelfDrag(_ sender: any NSDraggingInfo) -> Bool {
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
        let types = Set(pasteboard.types ?? [])
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            if types.contains(NSPasteboard.PasteboardType(promiseType)) {
                return true
            }
        }
        return false
    }

    private func setupLayers() {
        guard let rootLayer = layer else { return }

        // Anchor spring scaling at top-center (0.5, 1.0 in non-flipped AppKit coordinates)
        // so the top edge stays locked flush against the MacBook bezel during expand.
        pillContainerLayer.anchorPoint = CGPoint(x: 0.5, y: 1.0)
        pillContainerLayer.masksToBounds = false
        rootLayer.addSublayer(pillContainerLayer)

        // Layer 1 (underneath): Outward-only cyan glow cast behind the solid black pill fill so
        // inward shadow blur is completely masked out (zero cloudy gray halo inside the notch).
        outerGlowLayer.fillColor = NSColor.clear.cgColor
        outerGlowLayer.lineWidth = 2.4
        outerGlowLayer.lineCap = .butt
        outerGlowLayer.lineJoin = .round
        outerGlowLayer.opacity = 0.45
        pillContainerLayer.addSublayer(outerGlowLayer)

        // Layer 2 (middle): Pure #000000 hardware-notch black fill masking any inward glow.
        pillFillLayer.fillColor = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0).cgColor
        pillFillLayer.strokeColor = nil
        pillContainerLayer.addSublayer(pillFillLayer)

        // Layer 3 (top): Crisp shadowless open-U cyan rim along left, bottom, and right edges only
        // (NO top horizontal cyan stroke where the pill joins the physical black bezel).
        glowRimLayer.fillColor = NSColor.clear.cgColor
        glowRimLayer.lineWidth = 1.5
        glowRimLayer.lineCap = .butt
        glowRimLayer.lineJoin = .round
        glowRimLayer.shadowOpacity = 0.0
        glowRimLayer.opacity = 0.65
        pillContainerLayer.addSublayer(glowRimLayer)
    }

    private func setupContent() {
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: "Drop to Shelf")?
            .withSymbolConfiguration(symbolConfig)
        iconView.contentTintColor = NSColor(srgbRed: 0.30, green: 0.85, blue: 1.0, alpha: 1.0)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        contentStack.orientation = .horizontal
        contentStack.alignment = .centerY
        contentStack.spacing = 7
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.alphaValue = 0.0
        contentStack.addArrangedSubview(iconView)
        contentStack.addArrangedSubview(titleLabel)

        addSubview(contentStack)

        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),
            contentStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            contentStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            contentStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 14),
            contentStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14)
        ])

        setAccessibilityRole(.group)
        setAccessibilityLabel("MacBook Notch Drop Zone")
    }

    private func updatePillPaths() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let cornerRadius: CGFloat = isHovered ? 18.0 : 10.0
        let rimLineWidth: CGFloat = isHovered ? 2.0 : 1.4
        let rimInset = rimLineWidth * 0.5

        pillContainerLayer.bounds = bounds
        pillContainerLayer.position = CGPoint(x: bounds.midX, y: bounds.maxY)

        let fillPath = Self.makeBottomRoundedPath(in: bounds, bottomCornerRadius: cornerRadius)
        // Inset left, right, and bottom by half stroke width while keeping top flush at maxY.
        let rimRect = CGRect(
            x: bounds.minX + rimInset,
            y: bounds.minY + rimInset,
            width: max(0, bounds.width - rimLineWidth),
            height: max(0, bounds.height - rimInset)
        )
        let uRimPath = Self.makeOpenURimPath(
            in: rimRect,
            bottomCornerRadius: max(4.0, cornerRadius - rimInset)
        )

        outerGlowLayer.frame = bounds
        outerGlowLayer.path = uRimPath
        outerGlowLayer.lineWidth = isHovered ? 2.8 : 1.8

        pillFillLayer.frame = bounds
        pillFillLayer.path = fillPath

        glowRimLayer.frame = bounds
        glowRimLayer.path = uRimPath
        glowRimLayer.lineWidth = rimLineWidth

        CATransaction.commit()
    }

    private func applyColorsForCurrentAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let cyanGlow = NSColor(srgbRed: 0.24, green: 0.82, blue: 1.0, alpha: isHovered ? 0.96 : 0.72)
            let outerCyan = NSColor(srgbRed: 0.18, green: 0.78, blue: 1.0, alpha: isHovered ? 0.90 : 0.50)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Solid pure #000000 blends seamlessly into MacBook bezel and blocks inward glow haze.
            pillFillLayer.fillColor = NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0).cgColor

            outerGlowLayer.strokeColor = outerCyan.cgColor
            outerGlowLayer.shadowColor = cyanGlow.cgColor
            outerGlowLayer.shadowOffset = CGSize(width: 0, height: -1.5)
            outerGlowLayer.shadowRadius = isHovered ? 8.0 : 3.5
            outerGlowLayer.shadowOpacity = isHovered ? 0.80 : 0.35

            glowRimLayer.strokeColor = cyanGlow.cgColor
            glowRimLayer.shadowOpacity = 0.0
            CATransaction.commit()

            iconView.contentTintColor = cyanGlow
            titleLabel.textColor = .white
        }
    }

    /// Creates a `CGPath` flush at the top edge (`maxY`, `r = 0`) with smooth rounded bottom corners (`minY`).
    private static func makeBottomRoundedPath(in rect: CGRect, bottomCornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard rect.width > 0, rect.height > 0 else { return path }

        let r = min(bottomCornerRadius, rect.width * 0.5, rect.height)
        // Top-left (flush) -> Top-right (flush) -> Bottom-right (rounded) -> Bottom-left (rounded) -> close
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.minY),
            radius: r
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.minX, y: rect.maxY),
            radius: r
        )
        path.closeSubpath()
        return path
    }

    /// Creates an OPEN U-shaped `CGPath` along the left edge, bottom-left arc, bottom edge,
    /// bottom-right arc, and right edge — intentionally leaving the top (`maxY`) unstroked so
    /// no cyan seam cuts across where the Notch meets the physical MacBook bezel.
    internal static func makeOpenURimPath(in rect: CGRect, bottomCornerRadius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard rect.width > 0, rect.height > 0 else { return path }

        let r = min(bottomCornerRadius, rect.width * 0.5, rect.height)
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addArc(
            tangent1End: CGPoint(x: rect.minX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.minY),
            radius: r
        )
        path.addArc(
            tangent1End: CGPoint(x: rect.maxX, y: rect.minY),
            tangent2End: CGPoint(x: rect.maxX, y: rect.maxY),
            radius: r
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }

    internal var pillContainerAnchorPointForTesting: CGPoint {
        pillContainerLayer.anchorPoint
    }

    internal var glowRimPathForTesting: CGPath? {
        glowRimLayer.path
    }
}
