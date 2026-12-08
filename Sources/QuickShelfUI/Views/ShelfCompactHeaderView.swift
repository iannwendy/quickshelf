import AppKit
import QuartzCore
import QuickShelfCore

@MainActor
public final class ShelfCompactHeaderView: NSView {
    public var shelfColor: ShelfColor = .neutral {
        didSet {
            guard oldValue != shelfColor else { return }
            updateVisualState()
        }
    }

    public var isPinned: Bool = false {
        didSet {
            guard oldValue != isPinned else { return }
            updateVisualState()
        }
    }

    public var isKeyWindowActive: Bool = false {
        didSet {
            guard oldValue != isKeyWindowActive else { return }
            updateVisualState()
        }
    }

    public var isEmpty: Bool = true {
        didSet {
            guard oldValue != isEmpty else { return }
            updateVisualState()
        }
    }

    public var isOptionKeyHeld: Bool = false {
        didSet {
            guard oldValue != isOptionKeyHeld else { return }
            updateVisualState()
        }
    }

    public var onCloseOrClear: ((_ clearKeepOpen: Bool) -> Void)?
    public var onTogglePin: (() -> Void)?
    public var onOpenMoreMenu: ((_ anchorView: NSView) -> Void)?
    public var onContextMenuRequested: ((_ event: NSEvent) -> NSMenu?)?

    public var isShowingClearMorph: Bool {
        isOptionKeyHeld && !isEmpty
    }

    /// Dragging anywhere on the header background or centered grabber moves the shelf panel.
    /// Individual header buttons override `mouseDownCanMoveWindow = false` so clicks never drag.
    public override var mouseDownCanMoveWindow: Bool { true }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 32)
    }

    // MARK: - Subviews

    public let closeButton = HeaderCircleButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    public let pinButton = HeaderCircleButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    public let moreButton = HeaderCircleButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))

    /// Centered pulsing key-window grabber bar (`34×4 pt`, `cornerRadius: 2 pt`).
    /// Non-hit-testing so pointer drags over the grabber hit `ShelfCompactHeaderView` and move the window.
    public let grabberBarView = NonHitTestingView(frame: NSRect(x: 0, y: 0, width: 34, height: 4))

    private var lastWasClearMorph: Bool = false

    public convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: ShelfAppearance.compactSize.width, height: 32))
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        updateVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        closeButton.target = self
        closeButton.action = #selector(handleCloseOrClearClicked)
        closeButton.setAccessibilityRole(.button)

        pinButton.target = self
        pinButton.action = #selector(handleTogglePinClicked)
        pinButton.setAccessibilityRole(.button)

        moreButton.target = self
        moreButton.action = #selector(handleMoreMenuClicked)
        moreButton.setAccessibilityRole(.button)
        moreButton.setAccessibilityLabel("Shelf Actions")
        moreButton.toolTip = "Quick Actions & Shelf Menu (⌘K)"

        grabberBarView.wantsLayer = true
        grabberBarView.translatesAutoresizingMaskIntoConstraints = false
        grabberBarView.layer?.cornerRadius = 2.0
        grabberBarView.layer?.cornerCurve = .continuous

        addSubview(closeButton)
        addSubview(grabberBarView)
        addSubview(pinButton)
        addSubview(moreButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),

            closeButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),

            grabberBarView.centerXAnchor.constraint(equalTo: centerXAnchor),
            grabberBarView.centerYAnchor.constraint(equalTo: centerYAnchor),
            grabberBarView.widthAnchor.constraint(equalToConstant: 34),
            grabberBarView.heightAnchor.constraint(equalToConstant: 4),

            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            moreButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: 20),
            moreButton.heightAnchor.constraint(equalToConstant: 20),

            pinButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor, constant: -4),
            pinButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            pinButton.widthAnchor.constraint(equalToConstant: 20),
            pinButton.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    public func updateVisualState() {
        let appearance = effectiveAppearance
        let clearMorph = isShowingClearMorph

        // 1. Close / Option-Clear Button
        let closeChanged = (clearMorph != lastWasClearMorph)
        lastWasClearMorph = clearMorph

        if clearMorph {
            let symbol = Self.makeSymbol("eraser.fill", fallback: "trash.slash", pointSize: 10.5, weight: .semibold)
            applyCloseButtonTransition(changed: closeChanged) {
                self.closeButton.image = symbol
                self.closeButton.contentTintColor = .systemOrange
                self.closeButton.restingCircleTint = NSColor.systemOrange.withAlphaComponent(0.16)
                self.closeButton.hoverCircleTint = NSColor.systemOrange.withAlphaComponent(0.26)
                self.closeButton.toolTip = "Clear All Items (Keep Shelf Open)"
                self.closeButton.setAccessibilityLabel("Clear All Items")
            }
        } else {
            let symbol = Self.makeSymbol("xmark", fallback: "xmark.circle", pointSize: 9.5, weight: .bold)
            applyCloseButtonTransition(changed: closeChanged) {
                self.closeButton.image = symbol
                self.closeButton.contentTintColor = .secondaryLabelColor
                self.closeButton.restingCircleTint = nil
                self.closeButton.hoverCircleTint = nil
                self.closeButton.toolTip = self.isEmpty
                    ? "Close Shelf (⌘W)"
                    : "Close Shelf (⌘W) · Option-Click to Clear Items"
                self.closeButton.setAccessibilityLabel("Close Shelf")
            }
        }
        closeButton.refreshAppearance()

        // 2. Centered Pulsing Grabber Bar
        let grabberColor = ShelfColorPalette.grabberColor(for: shelfColor, appearance: appearance)
        grabberBarView.layer?.backgroundColor = grabberColor.cgColor
        if let grabberLayer = grabberBarView.layer {
            ShelfMotion.applyGrabberPulse(to: grabberLayer, isKeyWindow: isKeyWindowActive)
        }

        // 3. Pin Button
        if isPinned {
            let accent = ShelfColorPalette.accentColor(for: shelfColor)
            pinButton.image = Self.makeSymbol("pin.fill", fallback: "pin", pointSize: 10.5, weight: .semibold)
            pinButton.contentTintColor = accent
            pinButton.restingCircleTint = ShelfColorPalette.resolve(accent, in: appearance).withAlphaComponent(0.15)
            pinButton.hoverCircleTint = ShelfColorPalette.resolve(accent, in: appearance).withAlphaComponent(0.24)
            pinButton.alphaValue = 1.0
            pinButton.toolTip = "Unpin Shelf (⌘P)"
            pinButton.setAccessibilityLabel("Unpin Shelf")
        } else {
            pinButton.image = Self.makeSymbol("pin", fallback: "pin.fill", pointSize: 10.5, weight: .medium)
            pinButton.contentTintColor = .tertiaryLabelColor
            pinButton.restingCircleTint = nil
            pinButton.hoverCircleTint = nil
            pinButton.alphaValue = 0.72
            pinButton.toolTip = "Pin Shelf (⌘P)"
            pinButton.setAccessibilityLabel("Pin Shelf")
        }
        pinButton.refreshAppearance()

        // 4. More Actions Button
        moreButton.image = Self.makeSymbol("ellipsis", fallback: "ellipsis.circle", pointSize: 11.0, weight: .bold)
        moreButton.contentTintColor = .secondaryLabelColor
        moreButton.restingCircleTint = nil
        moreButton.hoverCircleTint = nil
        moreButton.refreshAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualState()
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenuRequested?(event)
    }

    /// Convenience helper for right-click context menus embedding the 8-color swatch bar.
    public static func makeColorSwatchMenuItem(
        selectedColor: ShelfColor,
        onSelectColor: @escaping (ShelfColor) -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem()
        let bar = ShelfColorSwatchBar(selectedColor: selectedColor, onSelectColor: onSelectColor)
        bar.frame = NSRect(origin: .zero, size: bar.intrinsicContentSize)
        item.view = bar
        return item
    }

    private func applyCloseButtonTransition(changed: Bool, updates: () -> Void) {
        if changed, !ShelfMotion.isInstantHeadless {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.12
            closeButton.layer?.add(transition, forKey: "quickshelf.closeMorph")
        }
        updates()
    }

    @objc private func handleCloseOrClearClicked() {
        let optionFromEvent = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        let clearKeepOpen = !isEmpty && (isOptionKeyHeld || optionFromEvent)
        onCloseOrClear?(clearKeepOpen)
    }

    @objc private func handleTogglePinClicked() {
        onTogglePin?()
    }

    @objc private func handleMoreMenuClicked() {
        onOpenMoreMenu?(moreButton)
    }

    private static func makeSymbol(
        _ name: String,
        fallback: String,
        pointSize: CGFloat,
        weight: NSFont.Weight
    ) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
        return img?.withSymbolConfiguration(config)
    }
}

// MARK: - Circular Hover Control Button

@MainActor
public final class HeaderCircleButton: NonMovableControlButton {
    var restingCircleTint: NSColor?
    var hoverCircleTint: NSColor?

    private let circleLayer = CALayer()
    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    public override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        circleLayer.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        circleLayer.cornerRadius = 10.0
        circleLayer.cornerCurve = .continuous
        circleLayer.zPosition = -1
        layer?.insertSublayer(circleLayer, at: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func layout() {
        super.layout()
        let diameter = min(20.0, min(bounds.width, bounds.height) > 0 ? min(bounds.width, bounds.height) : 20.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        circleLayer.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        circleLayer.cornerRadius = diameter / 2.0
        circleLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    func refreshAppearance() {
        let appearance = effectiveAppearance
        let bg: NSColor
        if isHovered {
            if let hoverCircleTint {
                bg = hoverCircleTint
            } else {
                bg = ShelfColorPalette.resolve(.labelColor, in: appearance).withAlphaComponent(0.11)
            }
        } else if let restingCircleTint {
            bg = restingCircleTint
        } else {
            bg = .clear
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        circleLayer.backgroundColor = bg.cgColor
        CATransaction.commit()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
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

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        refreshAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
}
