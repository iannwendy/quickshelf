import AppKit
import QuartzCore
import QuickShelfCore

@MainActor
public final class ShelfSurfaceView: NSView {
    /// Always add subviews here — works cleanly across NSGlassEffectView (macOS 26+),
    /// NSVisualEffectView (macOS 14–15), Reduce Transparency opaque mode, and offscreenPreviewMode.
    public let contentContainer: NSView = {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    public var shelfColor: ShelfColor {
        didSet {
            guard oldValue != shelfColor else { return }
            refreshAppearance()
        }
    }

    public var cornerRadius: CGFloat {
        didSet {
            guard abs(oldValue - cornerRadius) > 0.01 else { return }
            invalidateMaskCache()
            refreshAppearance()
        }
    }

    /// `nil` rounds all 4 corners; `.left` or `.right` makes the screen-edge side flush (`0 pt` radius).
    public var maskedEdge: ShelfDockEdge? {
        didSet {
            guard oldValue != maskedEdge else { return }
            invalidateMaskCache()
            rebuildBackingHierarchyIfNeeded()
            refreshAppearance()
        }
    }

    public var isDropTargeted: Bool = false {
        didSet {
            guard oldValue != isDropTargeted else { return }
            updateRimAndGlowAppearance(animated: true)
        }
    }

    /// Set `true` ONLY by offscreen visual QA (`--render-visual-qa`) for deterministic translucent glass backdrop rendering.
    public var offscreenPreviewMode: Bool = false {
        didSet {
            guard oldValue != offscreenPreviewMode else { return }
            rebuildBackingHierarchyIfNeeded()
            refreshAppearance()
        }
    }

    /// `nil` observes `NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency`; non-nil overrides for tests & Visual QA.
    public var forceReduceTransparency: Bool? = nil {
        didSet {
            guard oldValue != forceReduceTransparency else { return }
            rebuildBackingHierarchyIfNeeded()
            refreshAppearance()
        }
    }

    public enum RenderingTier: Equatable, Sendable {
        case liquidGlass
        case visualEffect
        case opaqueReduceTransparency
        case offscreenPreview
    }

    public private(set) var activeRenderingTier: RenderingTier = .visualEffect

    // MARK: - Internal Backing & Overlay Views

    /// Stable host view holding `[tintWashView, contentContainer, rimOverlayView]` so reparenting
    /// between `NSGlassEffectView.contentView` and `self` never disturbs `contentContainer`'s Auto Layout constraints.
    private let innerHostView: NSView = {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        return view
    }()

    private let tintWashView = NonHitTestingView(frame: .zero)
    private let tintWashLayer = CALayer()
    private let specularGradientLayer = CAGradientLayer()

    private let rimOverlayView = NonHitTestingView(frame: .zero)
    private let outerRimLayer = CAShapeLayer()
    private let innerSpecularRimLayer = CAShapeLayer()
    private let dropGlowLayer = CAShapeLayer()

    private var glassBackingView: NSView? // Stored as NSView for macOS 14 deployment target compatibility
    private var visualEffectView: NSVisualEffectView?
    private var opaqueBackdropView: NonHitTestingView?
    private var offscreenGlassBackdropView: NonHitTestingView?
    private let offscreenGradientLayer = CAGradientLayer()
    private let offscreenShapeMaskLayer = CAShapeLayer()
    private let opaqueShapeMaskLayer = CAShapeLayer()
    private let tintShapeMaskLayer = CAShapeLayer()

    private var cachedMaskKey: String?
    private var activeBackingConstraints: [NSLayoutConstraint] = []
    private var innerHostEdgeConstraints: [NSLayoutConstraint] = []
    private var isObservingAccessibility: Bool = false
    private var isTornDown: Bool = false

    private static let dropGlowPulseKey = "quickshelf.surface.dropGlowPulse"

    public var isReduceTransparencyActive: Bool {
        forceReduceTransparency ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    public init(cornerRadius: CGFloat = ShelfAppearance.compactCornerRadius, shelfColor: ShelfColor = .neutral) {
        self.cornerRadius = cornerRadius
        self.shelfColor = shelfColor
        super.init(frame: NSRect(origin: .zero, size: ShelfAppearance.compactSize))
        wantsLayer = true
        layer?.masksToBounds = false
        setupInnerHierarchy()
        registerAccessibilityObserver()
        rebuildBackingHierarchyIfNeeded()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func setupInnerHierarchy() {
        tintWashView.wantsLayer = true
        tintWashView.translatesAutoresizingMaskIntoConstraints = false
        tintWashView.layer?.addSublayer(tintWashLayer)
        tintWashView.layer?.addSublayer(specularGradientLayer)
        tintWashView.layer?.mask = tintShapeMaskLayer

        rimOverlayView.wantsLayer = true
        rimOverlayView.translatesAutoresizingMaskIntoConstraints = false
        rimOverlayView.layer?.masksToBounds = false

        outerRimLayer.fillColor = nil
        outerRimLayer.lineWidth = 1.0
        rimOverlayView.layer?.addSublayer(outerRimLayer)

        innerSpecularRimLayer.fillColor = nil
        innerSpecularRimLayer.lineWidth = 1.0
        rimOverlayView.layer?.addSublayer(innerSpecularRimLayer)

        dropGlowLayer.fillColor = nil
        dropGlowLayer.lineWidth = 2.0
        dropGlowLayer.opacity = 0.0
        rimOverlayView.layer?.addSublayer(dropGlowLayer)

        innerHostView.addSubview(tintWashView)
        innerHostView.addSubview(contentContainer)
        innerHostView.addSubview(rimOverlayView)

        NSLayoutConstraint.activate([
            tintWashView.leadingAnchor.constraint(equalTo: innerHostView.leadingAnchor),
            tintWashView.trailingAnchor.constraint(equalTo: innerHostView.trailingAnchor),
            tintWashView.topAnchor.constraint(equalTo: innerHostView.topAnchor),
            tintWashView.bottomAnchor.constraint(equalTo: innerHostView.bottomAnchor),

            contentContainer.leadingAnchor.constraint(equalTo: innerHostView.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: innerHostView.trailingAnchor),
            contentContainer.topAnchor.constraint(equalTo: innerHostView.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: innerHostView.bottomAnchor),

            rimOverlayView.leadingAnchor.constraint(equalTo: innerHostView.leadingAnchor),
            rimOverlayView.trailingAnchor.constraint(equalTo: innerHostView.trailingAnchor),
            rimOverlayView.topAnchor.constraint(equalTo: innerHostView.topAnchor),
            rimOverlayView.bottomAnchor.constraint(equalTo: innerHostView.bottomAnchor)
        ])
    }

    private func registerAccessibilityObserver() {
        guard !isObservingAccessibility else { return }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleAccessibilityDisplayOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        isObservingAccessibility = true
    }

    @objc private func handleAccessibilityDisplayOptionsChanged(_ notification: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                guard !self.isTornDown else { return }
                self.rebuildBackingHierarchyIfNeeded()
                self.refreshAppearance()
            }
        } else {
            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                self.rebuildBackingHierarchyIfNeeded()
                self.refreshAppearance()
            }
        }
    }

    private func desiredRenderingTier() -> RenderingTier {
        if isReduceTransparencyActive {
            return .opaqueReduceTransparency
        }
        if offscreenPreviewMode {
            return .offscreenPreview
        }
        if #available(macOS 26.0, *), maskedEdge == nil {
            return .liquidGlass
        }
        return .visualEffect
    }

    private func rebuildBackingHierarchyIfNeeded() {
        let targetTier = desiredRenderingTier()
        let needsMount = innerHostView.superview == nil || activeRenderingTier != targetTier
        guard needsMount else { return }

        // Deactivate old edge constraints and detach existing backing cleanly while preserving
        // `innerHostView` & `contentContainer` (and all caller constraints inside `contentContainer`).
        NSLayoutConstraint.deactivate(activeBackingConstraints)
        activeBackingConstraints = []
        NSLayoutConstraint.deactivate(innerHostEdgeConstraints)
        innerHostEdgeConstraints = []

        if #available(macOS 26.0, *), let glass = glassBackingView as? NSGlassEffectView {
            glass.contentView = nil
            glass.removeFromSuperview()
        }
        visualEffectView?.removeFromSuperview()
        opaqueBackdropView?.removeFromSuperview()
        offscreenGlassBackdropView?.removeFromSuperview()
        innerHostView.removeFromSuperview()

        activeRenderingTier = targetTier

        switch targetTier {
        case .liquidGlass:
            if #available(macOS 26.0, *) {
                let glass: NSGlassEffectView
                if let existing = glassBackingView as? NSGlassEffectView {
                    glass = existing
                } else {
                    glass = NSGlassEffectView(frame: bounds)
                    glass.translatesAutoresizingMaskIntoConstraints = false
                    glass.style = .regular
                    glassBackingView = glass
                }
                glass.translatesAutoresizingMaskIntoConstraints = false
                glass.cornerRadius = cornerRadius
                addSubview(glass)
                activeBackingConstraints = Self.pinEdges(of: glass, to: self)

                // CRITICAL macOS 26 invariant: ALWAYS embed via `contentView`, NEVER arbitrary `addSubview`.
                // Note: NSGlassEffectView internally manages `contentView` with Auto Layout constraints.
                innerHostView.translatesAutoresizingMaskIntoConstraints = false
                glass.contentView = innerHostView
            }

        case .visualEffect:
            let vev: NSVisualEffectView
            if let existing = visualEffectView {
                vev = existing
            } else {
                vev = NSVisualEffectView(frame: bounds)
                vev.blendingMode = .behindWindow
                vev.material = .hudWindow
                vev.state = .active
                vev.translatesAutoresizingMaskIntoConstraints = false
                visualEffectView = vev
            }
            vev.translatesAutoresizingMaskIntoConstraints = false
            addSubview(vev)
            activeBackingConstraints = Self.pinEdges(of: vev, to: self)

            innerHostView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(innerHostView)
            innerHostEdgeConstraints = Self.pinEdges(of: innerHostView, to: self)

        case .opaqueReduceTransparency:
            let opaque: NonHitTestingView
            if let existing = opaqueBackdropView {
                opaque = existing
            } else {
                opaque = NonHitTestingView(frame: bounds)
                opaque.wantsLayer = true
                opaque.translatesAutoresizingMaskIntoConstraints = false
                opaque.layer?.mask = opaqueShapeMaskLayer
                opaqueBackdropView = opaque
            }
            opaque.translatesAutoresizingMaskIntoConstraints = false
            addSubview(opaque)
            activeBackingConstraints = Self.pinEdges(of: opaque, to: self)

            innerHostView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(innerHostView)
            innerHostEdgeConstraints = Self.pinEdges(of: innerHostView, to: self)

        case .offscreenPreview:
            let preview: NonHitTestingView
            if let existing = offscreenGlassBackdropView {
                preview = existing
            } else {
                preview = NonHitTestingView(frame: bounds)
                preview.wantsLayer = true
                preview.translatesAutoresizingMaskIntoConstraints = false
                offscreenGradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
                offscreenGradientLayer.endPoint = CGPoint(x: 0.5, y: 0.0)
                preview.layer?.addSublayer(offscreenGradientLayer)
                preview.layer?.mask = offscreenShapeMaskLayer
                offscreenGlassBackdropView = preview
            }
            preview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(preview)
            activeBackingConstraints = Self.pinEdges(of: preview, to: self)

            innerHostView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(innerHostView)
            innerHostEdgeConstraints = Self.pinEdges(of: innerHostView, to: self)
        }

        needsLayout = true
    }

    private static func pinEdges(of child: NSView, to parent: NSView) -> [NSLayoutConstraint] {
        let constraints = [
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
        ]
        NSLayoutConstraint.activate(constraints)
        return constraints
    }

    public func refreshAppearance() {
        guard !isTornDown else { return }
        rebuildBackingHierarchyIfNeeded()

        let appearance = effectiveAppearance
        let isDark = ShelfAppearance.isDarkAppearance(appearance)

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let clearWhite = NSColor.white.withAlphaComponent(0.0).cgColor

        switch activeRenderingTier {
        case .liquidGlass:
            if #available(macOS 26.0, *), let glass = glassBackingView as? NSGlassEffectView {
                glass.cornerRadius = cornerRadius
                glass.style = .regular
                glass.tintColor = ShelfColorPalette.glassTintColor(for: shelfColor, appearance: appearance)
            }
            // Glass handles base tint; keep wash subtle or clear at rest
            tintWashLayer.backgroundColor = NSColor.clear.cgColor
            specularGradientLayer.colors = [
                NSColor.white.withAlphaComponent(isDark ? 0.06 : 0.18).cgColor,
                clearWhite
            ]

        case .visualEffect:
            if let vev = visualEffectView {
                vev.material = .hudWindow
                vev.blendingMode = .behindWindow
                vev.state = .active
                updateVisualEffectMaskIfNeeded(on: vev)
            }
            let wash = ShelfColorPalette.tintWashColor(for: shelfColor, appearance: appearance)
            tintWashLayer.backgroundColor = wash.cgColor
            specularGradientLayer.colors = [
                NSColor.white.withAlphaComponent(isDark ? 0.08 : 0.24).cgColor,
                clearWhite
            ]

        case .opaqueReduceTransparency:
            let solidBg = ShelfColorPalette.opaqueBackgroundColor(for: shelfColor, appearance: appearance)
            opaqueBackdropView?.layer?.backgroundColor = solidBg.cgColor
            tintWashLayer.backgroundColor = NSColor.clear.cgColor
            specularGradientLayer.colors = [clearWhite, clearWhite]

        case .offscreenPreview:
            if isDark {
                offscreenGradientLayer.colors = [
                    NSColor(srgbRed: 0.18, green: 0.19, blue: 0.23, alpha: 0.88).cgColor,
                    NSColor(srgbRed: 0.13, green: 0.14, blue: 0.17, alpha: 0.85).cgColor,
                    NSColor(srgbRed: 0.10, green: 0.11, blue: 0.14, alpha: 0.90).cgColor
                ]
            } else {
                offscreenGradientLayer.colors = [
                    NSColor(srgbRed: 0.98, green: 0.985, blue: 0.995, alpha: 0.88).cgColor,
                    NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 0.82).cgColor,
                    NSColor(srgbRed: 0.91, green: 0.925, blue: 0.955, alpha: 0.86).cgColor
                ]
            }
            offscreenGradientLayer.locations = [0.0, 0.52, 1.0]
            let wash = ShelfColorPalette.tintWashColor(for: shelfColor, appearance: appearance)
            tintWashLayer.backgroundColor = wash.cgColor
            specularGradientLayer.colors = [
                NSColor.white.withAlphaComponent(isDark ? 0.08 : 0.28).cgColor,
                clearWhite
            ]
        }

        specularGradientLayer.startPoint = CGPoint(x: 0.5, y: 1.0)
        specularGradientLayer.endPoint = CGPoint(x: 0.5, y: 0.45)

        updateShapeGeometry()
        updateRimAndGlowAppearance(animated: false)

        CATransaction.commit()
    }

    public func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        if isObservingAccessibility {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            isObservingAccessibility = false
        }
        dropGlowLayer.removeAllAnimations()
        layer?.removeAllAnimations()
        innerHostView.layer?.removeAllAnimations()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    public override func layout() {
        super.layout()
        guard !isTornDown else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        if let vev = visualEffectView, vev.superview != nil {
            updateVisualEffectMaskIfNeeded(on: vev)
        }

        updateShapeGeometry()
        CATransaction.commit()
    }

    private func invalidateMaskCache() {
        cachedMaskKey = nil
    }

    private func updateVisualEffectMaskIfNeeded(on vev: NSVisualEffectView) {
        let edgeKey = maskedEdge?.rawValue ?? "all"
        let key = "\(Int(cornerRadius.rounded()))_\(edgeKey)"
        guard cachedMaskKey != key else { return }
        cachedMaskKey = key
        vev.maskImage = Self.makeNineSliceMaskImage(cornerRadius: cornerRadius, maskedEdge: maskedEdge)
    }

    private func updateShapeGeometry() {
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }

        let fullPath = Self.makeRoundedRectPath(in: b, cornerRadius: cornerRadius, maskedEdge: maskedEdge)
        tintWashLayer.frame = b
        specularGradientLayer.frame = b
        tintShapeMaskLayer.frame = b
        tintShapeMaskLayer.path = fullPath

        offscreenGradientLayer.frame = b
        offscreenShapeMaskLayer.frame = b
        offscreenShapeMaskLayer.path = fullPath

        opaqueShapeMaskLayer.frame = b
        opaqueShapeMaskLayer.path = fullPath

        let outerInset: CGFloat = isReduceTransparencyActive ? 0.75 : 0.5
        let outerRect = b.insetBy(dx: outerInset, dy: outerInset)
        let outerRadius = max(0, cornerRadius - outerInset)
        outerRimLayer.frame = b
        outerRimLayer.path = Self.makeRoundedRectPath(in: outerRect, cornerRadius: outerRadius, maskedEdge: maskedEdge)

        let innerRect = b.insetBy(dx: 1.5, dy: 1.5)
        let innerRadius = max(0, cornerRadius - 1.5)
        innerSpecularRimLayer.frame = b
        innerSpecularRimLayer.path = Self.makeRoundedRectPath(in: innerRect, cornerRadius: innerRadius, maskedEdge: maskedEdge)

        let glowRect = b.insetBy(dx: 1.0, dy: 1.0)
        let glowRadius = max(0, cornerRadius - 1.0)
        dropGlowLayer.frame = b
        dropGlowLayer.path = Self.makeRoundedRectPath(in: glowRect, cornerRadius: glowRadius, maskedEdge: maskedEdge)
    }

    private func updateRimAndGlowAppearance(animated: Bool) {
        let appearance = effectiveAppearance
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast

        CATransaction.begin()
        CATransaction.setDisableActions(!animated || !ShelfMotion.shouldAnimate)

        if isReduceTransparencyActive {
            outerRimLayer.lineWidth = increaseContrast ? 2.0 : 1.5
            let baseStroke: NSColor
            if isDropTargeted {
                baseStroke = ShelfColorPalette.rimBorderColor(for: shelfColor, isDropTargeted: true, appearance: appearance)
            } else if shelfColor == .neutral {
                baseStroke = ShelfColorPalette.resolve(.separatorColor, in: appearance)
            } else {
                baseStroke = ShelfColorPalette.resolve(ShelfColorPalette.accentColor(for: shelfColor), in: appearance)
                    .withAlphaComponent(increaseContrast ? 0.85 : 0.68)
            }
            outerRimLayer.strokeColor = baseStroke.cgColor
            innerSpecularRimLayer.strokeColor = NSColor.clear.cgColor
        } else {
            outerRimLayer.lineWidth = 1.0
            let rimColor = ShelfColorPalette.rimBorderColor(for: shelfColor, isDropTargeted: false, appearance: appearance)
            outerRimLayer.strokeColor = rimColor.cgColor

            if isDark {
                let innerColor = shelfColor == .neutral
                    ? NSColor.white.withAlphaComponent(0.10)
                    : ShelfColorPalette.resolve(ShelfColorPalette.accentColor(for: shelfColor), in: appearance).withAlphaComponent(0.24)
                innerSpecularRimLayer.strokeColor = innerColor.cgColor
            } else {
                innerSpecularRimLayer.strokeColor = NSColor.white.withAlphaComponent(0.65).cgColor
            }
        }

        let glowColor = ShelfColorPalette.rimBorderColor(for: shelfColor, isDropTargeted: true, appearance: appearance)
        dropGlowLayer.strokeColor = glowColor.cgColor
        dropGlowLayer.shadowColor = glowColor.cgColor
        dropGlowLayer.shadowOpacity = isDropTargeted ? 0.55 : 0.0
        dropGlowLayer.shadowRadius = 6.0
        dropGlowLayer.shadowOffset = .zero

        if isDropTargeted {
            let accentWash = ShelfColorPalette.resolve(ShelfColorPalette.accentColor(for: shelfColor), in: appearance)
                .withAlphaComponent(isDark ? 0.14 : 0.09)
            if activeRenderingTier == .visualEffect || activeRenderingTier == .offscreenPreview {
                let baseWash = ShelfColorPalette.tintWashColor(for: shelfColor, appearance: appearance)
                tintWashLayer.backgroundColor = (shelfColor == .neutral ? accentWash : baseWash.blended(withFraction: 0.35, of: accentWash) ?? accentWash).cgColor
            } else if activeRenderingTier == .liquidGlass {
                tintWashLayer.backgroundColor = accentWash.withAlphaComponent(0.08).cgColor
            }
            dropGlowLayer.opacity = 1.0
            if ShelfMotion.shouldAnimate {
                if dropGlowLayer.animation(forKey: Self.dropGlowPulseKey) == nil {
                    let pulse = ShelfMotion.makeBasic(
                        keyPath: "opacity",
                        duration: 1.0,
                        timingFunction: CAMediaTimingFunction(name: .easeInEaseOut),
                        ambient: true
                    )
                    pulse.fromValue = 0.58
                    pulse.toValue = 0.98
                    pulse.autoreverses = true
                    pulse.repeatCount = .infinity
                    dropGlowLayer.add(pulse, forKey: Self.dropGlowPulseKey)
                }
            } else {
                dropGlowLayer.removeAnimation(forKey: Self.dropGlowPulseKey)
            }
        } else {
            dropGlowLayer.removeAnimation(forKey: Self.dropGlowPulseKey)
            dropGlowLayer.opacity = 0.0
            if activeRenderingTier == .visualEffect || activeRenderingTier == .offscreenPreview {
                tintWashLayer.backgroundColor = ShelfColorPalette.tintWashColor(for: shelfColor, appearance: appearance).cgColor
            } else {
                tintWashLayer.backgroundColor = NSColor.clear.cgColor
            }
        }

        CATransaction.commit()
    }

    // MARK: - Continuous Rounded Rect & 9-Slice Mask Builders

    /// Constructs a crisp rounded-rectangle path supporting either all-4-corners rounded
    /// or flush edge docking (`maskedEdge == .left` -> left corners 0pt; `.right` -> right corners 0pt).
    public static func makeRoundedRectPath(in rect: CGRect, cornerRadius: CGFloat, maskedEdge: ShelfDockEdge?) -> CGPath {
        let clampedR = max(0, min(cornerRadius, min(rect.width, rect.height) / 2.0))
        guard clampedR > 0 else {
            return CGPath(rect: rect, transform: nil)
        }

        guard let maskedEdge else {
            return CGPath(roundedRect: rect, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
        }

        // AppKit non-flipped coordinates: minY = bottom, maxY = top
        let tl: CGFloat = (maskedEdge == .left) ? 0 : clampedR
        let bl: CGFloat = (maskedEdge == .left) ? 0 : clampedR
        let tr: CGFloat = (maskedEdge == .right) ? 0 : clampedR
        let br: CGFloat = (maskedEdge == .right) ? 0 : clampedR

        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + bl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - br, y: rect.minY))
        if br > 0 {
            path.addArc(
                center: CGPoint(x: rect.maxX - br, y: rect.minY + br),
                radius: br,
                startAngle: -.pi / 2,
                endAngle: 0,
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - tr))
        if tr > 0 {
            path.addArc(
                center: CGPoint(x: rect.maxX - tr, y: rect.maxY - tr),
                radius: tr,
                startAngle: 0,
                endAngle: .pi / 2,
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.minX + tl, y: rect.maxY))
        if tl > 0 {
            path.addArc(
                center: CGPoint(x: rect.minX + tl, y: rect.maxY - tl),
                radius: tl,
                startAngle: .pi / 2,
                endAngle: .pi,
                clockwise: false
            )
        }
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + bl))
        if bl > 0 {
            path.addArc(
                center: CGPoint(x: rect.minX + bl, y: rect.minY + bl),
                radius: bl,
                startAngle: .pi,
                endAngle: 3 * .pi / 2,
                clockwise: false
            )
        }
        path.closeSubpath()
        return path
    }

    /// Generates a 9-slice resizable mask image for `NSVisualEffectView` to prevent black corner artifacts.
    public static func makeNineSliceMaskImage(cornerRadius: CGFloat, maskedEdge: ShelfDockEdge?) -> NSImage? {
        let r = max(0, cornerRadius)
        guard r > 0 else { return nil }

        let cap = ceil(r) + 1.0
        let side = cap * 2.0 + 2.0
        let size = NSSize(width: side, height: side)

        let image = NSImage(size: size, flipped: false) { drawRect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let path = makeRoundedRectPath(in: drawRect, cornerRadius: r, maskedEdge: maskedEdge)
            ctx.addPath(path)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillPath()
            return true
        }
        image.capInsets = NSEdgeInsets(top: cap, left: cap, bottom: cap, right: cap)
        image.resizingMode = .stretch
        return image
    }
}
