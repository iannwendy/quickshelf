import AppKit
import QuartzCore
import QuickShelfCore

/// Pure geometry description for a card in the 3-card Desktop Stacks fan.
public struct StackCardPose: Equatable, Sendable {
    public let rotationDegrees: CGFloat
    public let offsetX: CGFloat
    public let offsetY: CGFloat
    public let scale: CGFloat
    public let opacity: Float

    public init(rotationDegrees: CGFloat, offsetX: CGFloat, offsetY: CGFloat, scale: CGFloat, opacity: Float) {
        self.rotationDegrees = rotationDegrees
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.scale = scale
        self.opacity = opacity
    }
}

@MainActor
public final class ShelfCompactStackView: NSView {
    public var shelfColor: ShelfColor = .neutral {
        didSet {
            guard oldValue != shelfColor else { return }
            refreshAppearance()
        }
    }

    public var isDropTargeted: Bool = false {
        didSet {
            guard oldValue != isDropTargeted else { return }
            updateDropTargetVisuals(animated: true)
        }
    }

    public var onBeginDragAll: ((_ event: NSEvent) -> Void)?
    public var onDoubleClickTopItem: (() -> Void)?

    /// CRITICAL P0-05 invariant: dragging anywhere on the stack drags ALL items out, NEVER moves the window.
    public override var mouseDownCanMoveWindow: Bool { false }

    public private(set) var displayedItems: [ShelfItem] = []

    /// Exposed for visual QA and unit tests checking count badge visibility & value.
    public var displayedBadgeText: String? {
        countBadgeContainer.isHidden ? nil : countBadgeLabel.stringValue
    }

    /// Exposed for tests verifying Desktop Stacks card count (`0...3`).
    public var visibleStackCardCount: Int {
        min(displayedItems.count, 3)
    }

    // MARK: - Subviews (ALL non-hit-testing / PassThrough so hitTest ALWAYS lands on `self`!)

    private let emptyWellContainer = NonHitTestingView(frame: .zero)
    private let emptyDashedBorderLayer = CAShapeLayer()
    private let emptyFillLayer = CALayer()
    private let emptyIconView = PassThroughImageView(frame: .zero)
    private let emptyPromptLabel = PassThroughTextField.makeLabel("Drop Files Here")
    private let emptySubHintLabel = PassThroughTextField.makeLabel("or press ⌘V to paste")

    private let stackStageView = NonHitTestingView(frame: .zero)
    /// Ordered back-to-front visually: index 2 = back, index 1 = middle, index 0 = front (top item).
    private let cardViews: [StackCardSlotView] = [
        StackCardSlotView(),
        StackCardSlotView(),
        StackCardSlotView()
    ]

    private let countBadgeContainer = NonHitTestingView(frame: .zero)
    private let countBadgeLabel = PassThroughTextField.makeLabel("")

    private var pendingThumbnailTokens: [UUID] = []
    private var lastTopContentKeys: [String] = []
    private var mouseDownPoint: NSPoint?
    private var mouseDownEvent: NSEvent?
    private var didStartDragForCurrentPress: Bool = false

    private static let cardSize = CGSize(width: 84, height: 84)
    private static let dragThreshold: CGFloat = 4.0

    public convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: 176, height: 122))
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        refreshAppearance()
        update(items: [], animateDropIn: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Exact Blueprint 1.4B Desktop Stacks Pose Table

    /// Returns exact Desktop Stacks poses ordered by card index (`0` = front/top, `1` = middle, `2` = back).
    public static func cardPoses(forItemCount count: Int) -> [StackCardPose] {
        switch count {
        case ...0:
            return []
        case 1:
            return [
                StackCardPose(rotationDegrees: 0.0, offsetX: 0.0, offsetY: 0.0, scale: 1.00, opacity: 1.00)
            ]
        case 2:
            return [
                StackCardPose(rotationDegrees: 1.5, offsetX: 2.0, offsetY: -1.0, scale: 1.00, opacity: 1.00),
                StackCardPose(rotationDegrees: -6.5, offsetX: -7.0, offsetY: 3.0, scale: 0.94, opacity: 0.90)
            ]
        default:
            return [
                StackCardPose(rotationDegrees: 0.0, offsetX: 0.0, offsetY: -1.0, scale: 1.00, opacity: 1.00),
                StackCardPose(rotationDegrees: -6.5, offsetX: -7.0, offsetY: 3.0, scale: 0.94, opacity: 0.92),
                StackCardPose(rotationDegrees: 7.5, offsetX: 8.0, offsetY: 4.0, scale: 0.88, opacity: 0.80)
            ]
        }
    }

    public static func formattedBadgeText(forCount count: Int) -> String? {
        guard count >= 2 else { return nil }
        return count > 99 ? "99+" : "\(count)"
    }

    // MARK: - Setup

    private func setupUI() {
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Shelf Items Stack")

        setupEmptyWell()
        setupStackStage()
        setupCountBadge()
    }

    private func setupEmptyWell() {
        emptyWellContainer.wantsLayer = true
        emptyWellContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyWellContainer.layer?.cornerRadius = 16.0
        emptyWellContainer.layer?.cornerCurve = .continuous

        emptyFillLayer.cornerRadius = 16.0
        emptyFillLayer.cornerCurve = .continuous
        emptyWellContainer.layer?.addSublayer(emptyFillLayer)

        emptyDashedBorderLayer.fillColor = nil
        emptyDashedBorderLayer.lineWidth = 1.5
        emptyDashedBorderLayer.lineDashPattern = [5, 4]
        emptyDashedBorderLayer.lineCap = .round
        emptyWellContainer.layer?.addSublayer(emptyDashedBorderLayer)

        let iconConfig = NSImage.SymbolConfiguration(pointSize: 24, weight: .regular)
        emptyIconView.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(iconConfig)
        emptyIconView.imageScaling = .scaleProportionallyDown
        emptyIconView.wantsLayer = true
        emptyIconView.translatesAutoresizingMaskIntoConstraints = false

        emptyPromptLabel.font = ShelfAppearance.compactEmptyPromptFont
        emptyPromptLabel.alignment = .center

        emptySubHintLabel.font = ShelfAppearance.compactEmptyHintFont
        emptySubHintLabel.alignment = .center

        let emptyStack = PassThroughStackView(views: [emptyIconView, emptyPromptLabel, emptySubHintLabel])
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 4
        emptyStack.setCustomSpacing(7, after: emptyIconView)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false

        emptyWellContainer.addSubview(emptyStack)
        addSubview(emptyWellContainer)

        NSLayoutConstraint.activate([
            emptyWellContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyWellContainer.centerYAnchor.constraint(equalTo: centerYAnchor),
            emptyWellContainer.widthAnchor.constraint(equalToConstant: 144),
            emptyWellContainer.heightAnchor.constraint(equalToConstant: 106),

            emptyIconView.widthAnchor.constraint(equalToConstant: 30),
            emptyIconView.heightAnchor.constraint(equalToConstant: 28),

            emptyStack.centerXAnchor.constraint(equalTo: emptyWellContainer.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyWellContainer.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyWellContainer.leadingAnchor, constant: 8),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyWellContainer.trailingAnchor, constant: -8)
        ])
    }

    private func setupStackStage() {
        stackStageView.wantsLayer = true
        stackStageView.layer?.masksToBounds = false
        stackStageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackStageView)

        NSLayoutConstraint.activate([
            stackStageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackStageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackStageView.topAnchor.constraint(equalTo: topAnchor),
            stackStageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        // Add back-to-front: cardViews[2] at bottom, cardViews[1] middle, cardViews[0] on top!
        for index in stride(from: 2, through: 0, by: -1) {
            let card = cardViews[index]
            stackStageView.addSubview(card)
            NSLayoutConstraint.activate([
                card.centerXAnchor.constraint(equalTo: stackStageView.centerXAnchor),
                card.centerYAnchor.constraint(equalTo: stackStageView.centerYAnchor),
                card.widthAnchor.constraint(equalToConstant: Self.cardSize.width),
                card.heightAnchor.constraint(equalToConstant: Self.cardSize.height)
            ])
        }
    }

    private func setupCountBadge() {
        countBadgeContainer.wantsLayer = true
        countBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        countBadgeContainer.layer?.cornerRadius = 10.0
        countBadgeContainer.layer?.cornerCurve = .continuous
        countBadgeContainer.layer?.borderWidth = 1.5
        countBadgeContainer.layer?.shadowColor = NSColor.black.cgColor
        countBadgeContainer.layer?.shadowOpacity = 0.25
        countBadgeContainer.layer?.shadowRadius = 3.5
        countBadgeContainer.layer?.shadowOffset = CGSize(width: 0, height: -1)

        countBadgeLabel.font = ShelfAppearance.countBadgeFont
        countBadgeLabel.alignment = .center
        countBadgeLabel.setContentHuggingPriority(.required, for: .horizontal)
        countBadgeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        countBadgeContainer.addSubview(countBadgeLabel)
        stackStageView.addSubview(countBadgeContainer)

        let frontFrame = cardViews[0].badgeAnchorView
        NSLayoutConstraint.activate([
            countBadgeContainer.heightAnchor.constraint(equalToConstant: 20),
            countBadgeContainer.widthAnchor.constraint(greaterThanOrEqualToConstant: 22),
            countBadgeContainer.centerXAnchor.constraint(equalTo: frontFrame.trailingAnchor, constant: 2),
            countBadgeContainer.centerYAnchor.constraint(equalTo: frontFrame.topAnchor, constant: -1),

            countBadgeLabel.leadingAnchor.constraint(equalTo: countBadgeContainer.leadingAnchor, constant: 6),
            countBadgeLabel.trailingAnchor.constraint(equalTo: countBadgeContainer.trailingAnchor, constant: -6),
            countBadgeLabel.centerYAnchor.constraint(equalTo: countBadgeContainer.centerYAnchor)
        ])
    }

    // MARK: - Public API

    public func update(items: [ShelfItem], animateDropIn: Bool = false) {
        displayedItems = items

        if items.isEmpty {
            cancelPendingThumbnails()
            lastTopContentKeys = []
            emptyWellContainer.isHidden = false
            stackStageView.isHidden = true
            countBadgeContainer.isHidden = true
            for card in cardViews {
                card.isHidden = true
            }
            setAccessibilityLabel("Empty Shelf Drop Zone")
            refreshAppearance()
            return
        }

        emptyWellContainer.isHidden = true
        stackStageView.isHidden = false

        let topThree = Array(items.prefix(3))
        let topKeys = topThree.map(\.contentKey)
        let topChanged = (topKeys != lastTopContentKeys)

        if topChanged {
            cancelPendingThumbnails()
            lastTopContentKeys = topKeys
        }

        let poses = Self.cardPoses(forItemCount: topThree.count)
        let thumbTargetSize = CGSize(width: 80, height: 80)

        for idx in 0..<3 {
            let card = cardViews[idx]
            if idx < topThree.count {
                let item = topThree[idx]
                card.isHidden = false
                card.configureStyle(for: item, appearance: effectiveAppearance)

                if topChanged {
                    let preview = ThumbnailCache.shared.synchronousPreview(for: item, size: thumbTargetSize, scale: 2.0)
                    card.setThumbnailImage(preview)

                    let expectedKey = item.contentKey
                    let token = ThumbnailCache.shared.requestThumbnail(for: item, size: thumbTargetSize, scale: 2.0) { [weak self] rendered in
                        guard let self,
                              idx < self.displayedItems.count,
                              self.displayedItems[idx].contentKey == expectedKey else {
                            return
                        }
                        self.cardViews[idx].setThumbnailImage(rendered)
                    }
                    pendingThumbnailTokens.append(token)
                }

                let pose = poses[idx]
                applyPose(pose, to: card, animated: animateDropIn && idx > 0)
            } else {
                card.isHidden = true
            }
        }

        if let badgeText = Self.formattedBadgeText(forCount: items.count) {
            countBadgeContainer.isHidden = false
            countBadgeLabel.stringValue = badgeText
        } else {
            countBadgeContainer.isHidden = true
        }

        setAccessibilityLabel(
            items.count == 1
                ? "Shelf item: \(items[0].title)"
                : "Shelf stack with \(items.count) items, top item \(items[0].title)"
        )

        refreshAppearance()

        if animateDropIn {
            let badgeLayer = countBadgeContainer.isHidden ? nil : countBadgeContainer.layer
            ShelfMotion.animateDropSettle(topCardLayer: cardViews[0].cardTransformLayer, badgeLayer: badgeLayer)
        }
    }

    public func cancelPendingThumbnails() {
        guard !pendingThumbnailTokens.isEmpty else { return }
        ThumbnailCache.shared.cancelAll(for: pendingThumbnailTokens)
        pendingThumbnailTokens.removeAll(keepingCapacity: false)
    }

    // MARK: - Appearance & Layout

    public override func layout() {
        super.layout()
        updateEmptyWellPath()
        reapplyCurrentPoses()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func refreshAppearance() {
        let appearance = effectiveAppearance
        let isDark = ShelfAppearance.isDarkAppearance(appearance)

        // Empty drop well visuals
        updateEmptyWellPath()
        let accent = ShelfColorPalette.resolve(ShelfColorPalette.accentColor(for: shelfColor), in: appearance)
        if isDropTargeted {
            emptyDashedBorderLayer.strokeColor = ShelfColorPalette.rimBorderColor(
                for: shelfColor,
                isDropTargeted: true,
                appearance: appearance
            ).cgColor
            emptyDashedBorderLayer.lineDashPattern = nil
            emptyDashedBorderLayer.lineWidth = 2.0
            emptyFillLayer.backgroundColor = accent.withAlphaComponent(isDark ? 0.16 : 0.11).cgColor
            emptyIconView.contentTintColor = accent
            emptyPromptLabel.textColor = .labelColor
        } else {
            let strokeColor: NSColor
            if shelfColor == .neutral {
                strokeColor = ShelfColorPalette.resolve(.tertiaryLabelColor, in: appearance).withAlphaComponent(0.55)
            } else {
                strokeColor = accent.withAlphaComponent(isDark ? 0.48 : 0.42)
            }
            emptyDashedBorderLayer.strokeColor = strokeColor.cgColor
            emptyDashedBorderLayer.lineDashPattern = [5, 4]
            emptyDashedBorderLayer.lineWidth = 1.5
            emptyFillLayer.backgroundColor = NSColor.clear.cgColor
            emptyIconView.contentTintColor = .secondaryLabelColor
            emptyPromptLabel.textColor = .secondaryLabelColor
        }
        emptySubHintLabel.textColor = .tertiaryLabelColor

        // Stack cards
        for (idx, card) in cardViews.enumerated() where idx < displayedItems.count {
            card.refreshAppearance(for: displayedItems[idx], appearance: appearance)
        }

        // Count Badge Pill (WCAG AA compliant on all 8 colors including .yellow!)
        let badgeBg = ShelfColorPalette.resolve(ShelfColorPalette.badgeBackgroundColor(for: shelfColor), in: appearance)
        let badgeFg = ShelfColorPalette.badgeForegroundColor(for: shelfColor)
        let badgeBorder = isDark
            ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 0.92)
            : NSColor.white.withAlphaComponent(0.95)
        countBadgeContainer.layer?.backgroundColor = badgeBg.cgColor
        countBadgeContainer.layer?.borderColor = badgeBorder.cgColor
        countBadgeLabel.textColor = badgeFg
    }

    private func updateEmptyWellPath() {
        let wellBounds = emptyWellContainer.bounds
        guard wellBounds.width > 0, wellBounds.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        emptyFillLayer.frame = wellBounds
        emptyDashedBorderLayer.frame = wellBounds
        let inset = wellBounds.insetBy(dx: 1.0, dy: 1.0)
        emptyDashedBorderLayer.path = CGPath(roundedRect: inset, cornerWidth: 15, cornerHeight: 15, transform: nil)
        CATransaction.commit()
    }

    private func updateDropTargetVisuals(animated: Bool) {
        refreshAppearance()

        if displayedItems.isEmpty {
            if let iconLayer = emptyIconView.layer {
                let targetScale: CGFloat = isDropTargeted ? 1.12 : 1.0
                let targetTransform = isDropTargeted
                    ? ShelfMotion.centeredTransform(for: iconLayer, scale: targetScale)
                    : CATransform3DIdentity
                if animated && ShelfMotion.shouldAnimate {
                    let spring = ShelfMotion.makeSpring(
                        keyPath: "transform",
                        mass: 1.0,
                        stiffness: isDropTargeted ? 420 : 360,
                        damping: isDropTargeted ? 22 : 26
                    )
                    spring.fromValue = NSValue(caTransform3D: iconLayer.presentation()?.transform ?? iconLayer.transform)
                    spring.toValue = NSValue(caTransform3D: targetTransform)
                    iconLayer.transform = targetTransform
                    iconLayer.add(spring, forKey: "quickshelf.emptyIconHover")
                } else {
                    iconLayer.removeAnimation(forKey: "quickshelf.emptyIconHover")
                    iconLayer.transform = ShelfMotion.reduceMotion ? CATransform3DIdentity : targetTransform
                }
            }
        } else {
            if let stageLayer = stackStageView.layer {
                ShelfMotion.animateDropHover(layer: stageLayer, targeted: isDropTargeted)
            }
            reapplyCurrentPoses(animated: animated)
        }
    }

    private func reapplyCurrentPoses(animated: Bool = false) {
        let visibleCount = min(displayedItems.count, 3)
        guard visibleCount > 0 else { return }
        let poses = Self.cardPoses(forItemCount: visibleCount)
        for idx in 0..<visibleCount {
            applyPose(poses[idx], to: cardViews[idx], animated: animated)
        }
    }

    private func applyPose(_ pose: StackCardPose, to card: StackCardSlotView, animated: Bool) {
        // Apply fan transform to the dedicated non-view `cardTransformLayer` (anchorPoint = 0.5, 0.5)
        // so AppKit's `_updateLayerGeometryFromView` during `displayIfNeeded()` NEVER resets it!
        let cardLayer = card.cardTransformLayer
        // Slight extra fan spread when a new drag hovers over a populated stack
        let hoverSpread: CGFloat = (isDropTargeted && pose.rotationDegrees != 0) ? (pose.rotationDegrees > 0 ? 1.8 : -1.8) : 0.0
        let hoverExtraX: CGFloat = (isDropTargeted && pose.offsetX != 0) ? (pose.offsetX > 0 ? 2.0 : -2.0) : 0.0

        let finalDegrees = pose.rotationDegrees + hoverSpread
        // Negative radians in non-flipped AppKit coordinates so -6.5° tilts counter-clockwise/left and +7.5° tilts clockwise/right
        let radians = -finalDegrees * .pi / 180.0

        // Blueprint offsetY is positive downward -> negate for AppKit bottom-up coordinates
        let tx = pose.offsetX + hoverExtraX
        let ty = -pose.offsetY

        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, tx, ty, 0)
        transform = CATransform3DRotate(transform, radians, 0, 0, 1)
        transform = CATransform3DScale(transform, pose.scale, pose.scale, 1.0)

        let effectiveOpacity: Float = {
            if let idx = cardViews.firstIndex(where: { $0 === card }),
               idx < displayedItems.count,
               case .missing = displayedItems[idx].availability {
                return pose.opacity * 0.55
            }
            return pose.opacity
        }()

        if animated && ShelfMotion.shouldAnimate {
            let spring = ShelfMotion.makeSpring(keyPath: "transform", mass: 1.0, stiffness: 300, damping: 24)
            spring.fromValue = NSValue(caTransform3D: cardLayer.presentation()?.transform ?? cardLayer.transform)
            spring.toValue = NSValue(caTransform3D: transform)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cardLayer.transform = transform
            cardLayer.opacity = effectiveOpacity
            cardLayer.add(spring, forKey: "quickshelf.stackFan")
            CATransaction.commit()
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cardLayer.removeAnimation(forKey: "quickshelf.stackFan")
            cardLayer.transform = transform
            cardLayer.opacity = effectiveOpacity
            CATransaction.commit()
        }
    }

    /// Exposed internally for regression testing that Desktop Stacks transforms survive `displayIfNeeded()`.
    internal func cardTransformForTesting(at index: Int) -> CATransform3D {
        guard index >= 0, index < cardViews.count else { return CATransform3DIdentity }
        return cardViews[index].cardTransformLayer.transform
    }

    // MARK: - Pointer & Drag-Out Initiation

    public override func mouseDown(with event: NSEvent) {
        guard !displayedItems.isEmpty else {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount == 2 {
            mouseDownPoint = nil
            mouseDownEvent = nil
            didStartDragForCurrentPress = false
            onDoubleClickTopItem?()
            return
        }

        mouseDownPoint = convert(event.locationInWindow, from: nil)
        mouseDownEvent = event
        didStartDragForCurrentPress = false
    }

    public override func mouseDragged(with event: NSEvent) {
        guard !displayedItems.isEmpty,
              let start = mouseDownPoint,
              !didStartDragForCurrentPress else {
            return
        }
        let current = convert(event.locationInWindow, from: nil)
        let distance = hypot(current.x - start.x, current.y - start.y)
        guard distance >= Self.dragThreshold else { return }

        didStartDragForCurrentPress = true
        let triggerEvent = mouseDownEvent ?? event
        mouseDownPoint = nil
        mouseDownEvent = nil
        onBeginDragAll?(triggerEvent)
    }

    public override func mouseUp(with event: NSEvent) {
        mouseDownPoint = nil
        mouseDownEvent = nil
        didStartDragForCurrentPress = false
    }
}

// MARK: - Individual Desktop Stack Card Slot

@MainActor
private final class StackCardSlotView: NSView {
    private enum CardFrameStyle {
        case photoPrint // Images, PDFs, videos -> crisp 2.5pt white print frame + shadow
        case miniCard   // Text snippets & URLs -> clean card shadow, edge-to-edge rendered card
        case iconOnly   // Folders, apps, generic files -> pure macOS icon + soft shadow
    }

    /// Invisible Auto Layout anchor tracking the active fitted card frame so the count badge
    /// hugs the top-right corner of landscape/portrait photos dynamically.
    let badgeAnchorView = NonHitTestingView(frame: .zero)

    /// Pure non-view `CALayer` hosting all card visuals & Desktop Stacks fan transforms,
    /// completely immune to AppKit's `_updateLayerGeometryFromView` transform resets.
    let cardTransformLayer = CALayer()
    private let frameBackdropLayer = CALayer()
    private let imageClipLayer = CALayer()
    private let imageContentLayer = CALayer()

    private var frameStyle: CardFrameStyle = .iconOnly
    private var currentInset: CGFloat = 2.0
    private var currentImage: NSImage?
    private var currentBackdropSize: CGSize = CGSize(width: 84, height: 84)
    private var anchorWidthConstraint: NSLayoutConstraint!
    private var anchorHeightConstraint: NSLayoutConstraint!

    private static let maxCardSide: CGFloat = 84.0
    private static let minPhotoOuterSide: CGFloat = 44.0

    override var mouseDownCanMoveWindow: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        badgeAnchorView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badgeAnchorView)
        anchorWidthConstraint = badgeAnchorView.widthAnchor.constraint(equalToConstant: Self.maxCardSide)
        anchorHeightConstraint = badgeAnchorView.heightAnchor.constraint(equalToConstant: Self.maxCardSide)
        NSLayoutConstraint.activate([
            badgeAnchorView.centerXAnchor.constraint(equalTo: centerXAnchor),
            badgeAnchorView.centerYAnchor.constraint(equalTo: centerYAnchor),
            anchorWidthConstraint,
            anchorHeightConstraint
        ])

        cardTransformLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        cardTransformLayer.masksToBounds = false
        cardTransformLayer.bounds = CGRect(x: 0, y: 0, width: Self.maxCardSide, height: Self.maxCardSide)
        cardTransformLayer.position = CGPoint(x: Self.maxCardSide / 2.0, y: Self.maxCardSide / 2.0)

        frameBackdropLayer.cornerRadius = 10.0
        frameBackdropLayer.cornerCurve = .continuous
        frameBackdropLayer.masksToBounds = false
        frameBackdropLayer.shadowColor = NSColor.black.cgColor
        frameBackdropLayer.shadowOpacity = 0.28
        frameBackdropLayer.shadowRadius = 7.0
        frameBackdropLayer.shadowOffset = CGSize(width: 0, height: -3)

        imageClipLayer.masksToBounds = true
        imageClipLayer.cornerRadius = 8.0
        imageClipLayer.cornerCurve = .continuous

        imageContentLayer.contentsScale = 2.0
        imageContentLayer.contentsGravity = .resizeAspect
        imageContentLayer.magnificationFilter = .trilinear
        imageContentLayer.minificationFilter = .trilinear

        imageClipLayer.addSublayer(imageContentLayer)
        frameBackdropLayer.addSublayer(imageClipLayer)
        cardTransformLayer.addSublayer(frameBackdropLayer)
        layer?.addSublayer(cardTransformLayer)

        layoutCardLayers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        layoutCardLayers()
    }

    func configureStyle(for item: ShelfItem, appearance: NSAppearance) {
        let newStyle: CardFrameStyle
        switch item.payload {
        case .image:
            newStyle = .photoPrint
        case .text, .url:
            newStyle = .miniCard
        case .file(let filePayload):
            if filePayload.isDirectory || filePayload.isPackage || filePayload.isICloudPlaceholder {
                newStyle = .iconOnly
            } else if item.isImageFile || item.isPDFFile {
                newStyle = .photoPrint
            } else {
                let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm"]
                if let ext = item.fileExtension, videoExts.contains(ext) {
                    newStyle = .photoPrint
                } else {
                    newStyle = .iconOnly
                }
            }
        }

        frameStyle = newStyle
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch newStyle {
        case .photoPrint:
            currentInset = 2.5
            frameBackdropLayer.cornerRadius = 9.5
            imageClipLayer.cornerRadius = 7.0
        case .miniCard:
            currentInset = 0.0
            frameBackdropLayer.cornerRadius = 9.0
            imageClipLayer.cornerRadius = 9.0
        case .iconOnly:
            currentInset = 1.0
            frameBackdropLayer.cornerRadius = 10.0
            imageClipLayer.cornerRadius = 8.0
        }
        CATransaction.commit()

        updateBackdropSize(for: currentImage)
        refreshAppearance(for: item, appearance: appearance)
    }

    func setThumbnailImage(_ image: NSImage) {
        currentImage = image
        updateBackdropSize(for: image)
        updateImageLayerContents(image)
    }

    private func updateBackdropSize(for image: NSImage?) {
        let targetSize: CGSize
        let gravity: CALayerContentsGravity

        switch frameStyle {
        case .photoPrint:
            let imgSize = Self.resolvedImageSize(of: image)
            let ratio = (imgSize.width > 0 && imgSize.height > 0) ? (imgSize.width / imgSize.height) : 1.0
            let border = currentInset * 2.0
            let maxInner = Self.maxCardSide - border
            let minInner = Self.minPhotoOuterSide - border

            let rawInnerW: CGFloat
            let rawInnerH: CGFloat
            if ratio >= 1.0 {
                rawInnerW = maxInner
                rawInnerH = maxInner / ratio
            } else {
                rawInnerH = maxInner
                rawInnerW = maxInner * ratio
            }

            let clampedInnerW = min(maxInner, max(minInner, rawInnerW.rounded()))
            let clampedInnerH = min(maxInner, max(minInner, rawInnerH.rounded()))
            let actualRatio = clampedInnerW / max(1, clampedInnerH)
            let distortion = abs(actualRatio - ratio) / max(ratio, 0.01)

            // Standard photos & PDFs fill the frame 100% edge-to-edge with 0px letterbox;
            // extreme panoramas that hit the 44pt floor crop cleanly via resizeAspectFill.
            gravity = distortion < 0.08 ? .resize : .resizeAspectFill
            targetSize = CGSize(
                width: min(Self.maxCardSide, clampedInnerW + border),
                height: min(Self.maxCardSide, clampedInnerH + border)
            )

        case .miniCard:
            let imgSize = Self.resolvedImageSize(of: image)
            gravity = .resizeAspect
            if imgSize.width > 0 && imgSize.height > 0 {
                let scale = min(Self.maxCardSide / imgSize.width, Self.maxCardSide / imgSize.height)
                targetSize = CGSize(
                    width: min(Self.maxCardSide, max(48, (imgSize.width * scale).rounded())),
                    height: min(Self.maxCardSide, max(52, (imgSize.height * scale).rounded()))
                )
            } else {
                targetSize = CGSize(width: 78, height: Self.maxCardSide)
            }

        case .iconOnly:
            gravity = .resizeAspect
            targetSize = CGSize(width: 82, height: 82)
        }

        currentBackdropSize = targetSize
        anchorWidthConstraint.constant = targetSize.width
        anchorHeightConstraint.constant = targetSize.height

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageContentLayer.contentsGravity = gravity
        layoutCardLayers()
        CATransaction.commit()
    }

    private func layoutCardLayers() {
        let hostWidth = bounds.width > 0 ? bounds.width : Self.maxCardSide
        let hostHeight = bounds.height > 0 ? bounds.height : Self.maxCardSide

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cardTransformLayer.bounds = CGRect(x: 0, y: 0, width: hostWidth, height: hostHeight)
        cardTransformLayer.position = CGPoint(x: hostWidth / 2.0, y: hostHeight / 2.0)

        let fw = currentBackdropSize.width
        let fh = currentBackdropSize.height
        frameBackdropLayer.frame = CGRect(
            x: (hostWidth - fw) / 2.0,
            y: (hostHeight - fh) / 2.0,
            width: fw,
            height: fh
        )
        // Explicit shadowPath avoids offscreen alpha-channel shadow rasterization during 120Hz spring animations.
        if frameStyle == .iconOnly {
            frameBackdropLayer.shadowPath = nil
        } else if fw > 0, fh > 0 {
            let r = min(frameBackdropLayer.cornerRadius, min(fw, fh) / 2.0)
            frameBackdropLayer.shadowPath = CGPath(
                roundedRect: frameBackdropLayer.bounds,
                cornerWidth: r,
                cornerHeight: r,
                transform: nil
            )
        }
        let innerRect = frameBackdropLayer.bounds.insetBy(dx: currentInset, dy: currentInset)
        imageClipLayer.frame = innerRect
        imageContentLayer.frame = imageClipLayer.bounds
        CATransaction.commit()
    }

    private func updateImageLayerContents(_ image: NSImage) {
        let innerSize = CGSize(
            width: max(16, currentBackdropSize.width - currentInset * 2.0),
            height: max(16, currentBackdropSize.height - currentInset * 2.0)
        )
        let cgImg = Self.rasterizeRetinaCGImage(from: image, targetPointSize: innerSize, scale: 2.0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageContentLayer.contents = cgImg
        imageContentLayer.contentsScale = 2.0
        CATransaction.commit()
    }

    private static func rasterizeRetinaCGImage(from image: NSImage, targetPointSize: CGSize, scale: CGFloat) -> CGImage? {
        // Preserve native image aspect in the rasterized CGImage so `contentsGravity` works accurately
        let src = resolvedImageSize(of: image)
        let drawSize: CGSize
        if src.width > 0 && src.height > 0 {
            let ratio = src.width / src.height
            let maxSide = max(targetPointSize.width, targetPointSize.height)
            if ratio >= 1.0 {
                drawSize = CGSize(width: maxSide, height: max(1, (maxSide / ratio).rounded()))
            } else {
                drawSize = CGSize(width: max(1, (maxSide * ratio).rounded()), height: maxSide)
            }
        } else {
            drawSize = targetPointSize
        }

        let pixelW = max(1, Int((drawSize.width * scale).rounded()))
        let pixelH = max(1, Int((drawSize.height * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        ctx.scaleBy(x: scale, y: scale)
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        image.draw(
            in: NSRect(origin: .zero, size: drawSize),
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private static func resolvedImageSize(of image: NSImage?) -> CGSize {
        guard let image else { return CGSize(width: maxCardSide, height: maxCardSide) }
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return image.size
    }

    func refreshAppearance(for item: ShelfItem, appearance: NSAppearance) {
        let isDark = ShelfAppearance.isDarkAppearance(appearance)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch frameStyle {
        case .photoPrint:
            let borderWhite = isDark
                ? NSColor.white.withAlphaComponent(0.86)
                : NSColor.white.withAlphaComponent(0.95)
            frameBackdropLayer.backgroundColor = borderWhite.cgColor
            frameBackdropLayer.borderWidth = 0.5
            frameBackdropLayer.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.25)
                : NSColor.black.withAlphaComponent(0.14)).cgColor
            frameBackdropLayer.shadowOpacity = isDark ? 0.42 : 0.26
            frameBackdropLayer.shadowRadius = 7.0
            frameBackdropLayer.shadowOffset = CGSize(width: 0, height: -3)
            imageClipLayer.backgroundColor = (isDark
                ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.18, alpha: 1.0)
                : NSColor(srgbRed: 0.96, green: 0.97, blue: 0.98, alpha: 1.0)).cgColor

        case .miniCard:
            frameBackdropLayer.backgroundColor = NSColor.clear.cgColor
            frameBackdropLayer.borderWidth = 0.0
            frameBackdropLayer.shadowOpacity = isDark ? 0.36 : 0.22
            frameBackdropLayer.shadowRadius = 6.0
            frameBackdropLayer.shadowOffset = CGSize(width: 0, height: -2.5)
            imageClipLayer.backgroundColor = NSColor.clear.cgColor

        case .iconOnly:
            frameBackdropLayer.backgroundColor = NSColor.clear.cgColor
            frameBackdropLayer.borderWidth = 0.0
            frameBackdropLayer.shadowOpacity = isDark ? 0.34 : 0.20
            frameBackdropLayer.shadowRadius = 6.0
            frameBackdropLayer.shadowOffset = CGSize(width: 0, height: -2)
            imageClipLayer.backgroundColor = NSColor.clear.cgColor
        }
        CATransaction.commit()
    }
}
