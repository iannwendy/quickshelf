import AppKit
import QuartzCore
import QuickShelfCore

@MainActor
public final class ShelfToastBanner: NSView {
    public var onActionTapped: (() -> Void)?
    public var onDismissed: (() -> Void)?

    public var offscreenPreviewMode: Bool {
        get { surfaceView.offscreenPreviewMode }
        set {
            surfaceView.offscreenPreviewMode = newValue
            if newValue && isShowing {
                // Show a clear 72% countdown ring arc in static offscreen Visual QA renders
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                progressArcLayer.removeAnimation(forKey: Self.ringAnimationKey)
                progressArcLayer.strokeEnd = 0.72
                CATransaction.commit()
            }
        }
    }

    public private(set) var isShowing: Bool = false
    public private(set) var isCountdownPaused: Bool = false
    public private(set) var currentMessage: String = ""
    public private(set) var animationGeneration: UInt64 = 0

    public override var mouseDownCanMoveWindow: Bool { false }

    public override var intrinsicContentSize: NSSize {
        let messageWidth = ceil((currentMessage as NSString).size(withAttributes: [.font: ShelfAppearance.toastMessageFont]).width)
        let hasAction = !actionButton.isHidden
        let actionWidth = hasAction ? actionButton.intrinsicContentSize.width : 0
        // Horizontal padding (20) + icon (16) + ring (16) + inter-item gaps (2 or 3 * 8)
        let chromeWidth: CGFloat = 20 + 16 + 16 + (hasAction ? 24 : 16) + actionWidth
        let maxWidth: CGFloat = hasAction ? 340 : 280
        let desiredWidth = min(maxWidth, max(196, messageWidth + chromeWidth + 4))
        return NSSize(width: desiredWidth, height: ShelfAppearance.toastHeight)
    }

    // MARK: - Subviews & Layers

    private let surfaceView = ShelfSurfaceView(cornerRadius: 12, shelfColor: .neutral)
    private let iconView = PassThroughImageView(frame: .zero)
    private let messageLabel = PassThroughTextField.makeLabel("")
    private let actionButton = ToastActionPillButton(frame: .zero)
    private let ringContainer = NonHitTestingView(frame: NSRect(x: 0, y: 0, width: 16, height: 16))
    private let ringTrackLayer = CAShapeLayer()
    private let progressArcLayer = CAShapeLayer()

    private var currentSymbolName: String = "checkmark.circle.fill"
    private var pendingAction: (() -> Void)?
    private var dismissTimer: Timer?
    private var countdownStartTime: TimeInterval = 0
    private var remainingDuration: TimeInterval = 3.5
    private var trackingAreaRef: NSTrackingArea?

    private static let ringAnimationKey = "quickshelf.toast.countdownRing"
    private static let entryAnimationKey = "quickshelf.toast.entry"
    private static let exitAnimationKey = "quickshelf.toast.exit"

    public convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: 248, height: ShelfAppearance.toastHeight))
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        isHidden = true
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, window != nil {
            if isShowing {
                dismissImmediately()
            } else {
                dismissTimer?.invalidate()
                dismissTimer = nil
                isCountdownPaused = false
                layer?.removeAllAnimations()
                progressArcLayer.removeAllAnimations()
            }
        }
    }

    public override func removeFromSuperview() {
        if isShowing {
            dismissImmediately()
        } else {
            dismissTimer?.invalidate()
            dismissTimer = nil
            isCountdownPaused = false
            layer?.removeAllAnimations()
            progressArcLayer.removeAllAnimations()
        }
        super.removeFromSuperview()
    }

    public func teardown() {
        dismissImmediately()
        surfaceView.teardown()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        setAccessibilityElement(true)
        setAccessibilityRole(.group)

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceView)

        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        messageLabel.font = ShelfAppearance.toastMessageFont
        messageLabel.textColor = .labelColor
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        messageLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        actionButton.isBordered = false
        actionButton.bezelStyle = .inline
        actionButton.font = NSFont.systemFont(ofSize: 11.0, weight: .semibold)
        actionButton.alignment = .center
        actionButton.wantsLayer = true
        actionButton.layer?.cornerRadius = 6.0
        actionButton.layer?.cornerCurve = .continuous
        actionButton.target = self
        actionButton.action = #selector(handleActionButtonClicked)
        actionButton.isHidden = true
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        ringContainer.wantsLayer = true
        ringContainer.translatesAutoresizingMaskIntoConstraints = false

        ringTrackLayer.fillColor = nil
        ringTrackLayer.lineWidth = 1.6
        ringContainer.layer?.addSublayer(ringTrackLayer)

        progressArcLayer.fillColor = nil
        progressArcLayer.lineWidth = 1.85
        progressArcLayer.lineCap = .round
        progressArcLayer.strokeStart = 0.0
        progressArcLayer.strokeEnd = 1.0
        ringContainer.layer?.addSublayer(progressArcLayer)

        let rowStack = NSStackView(views: [iconView, messageLabel, actionButton, ringContainer])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false

        let container = surfaceView.contentContainer
        container.addSubview(rowStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: ShelfAppearance.toastHeight),

            surfaceView.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceView.topAnchor.constraint(equalTo: topAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: bottomAnchor),

            rowStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            rowStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            rowStack.centerYAnchor.constraint(equalTo: container.centerYAnchor),

            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            actionButton.heightAnchor.constraint(equalToConstant: 22),

            ringContainer.widthAnchor.constraint(equalToConstant: 16),
            ringContainer.heightAnchor.constraint(equalToConstant: 16)
        ])

        updateRingPath()
    }

    // MARK: - Public API

    public func show(
        message: String,
        symbolName: String = "checkmark.circle.fill",
        actionTitle: String? = nil,
        duration: TimeInterval = 3.5,
        onAction: (() -> Void)? = nil
    ) {
        animationGeneration &+= 1
        let generation = animationGeneration

        dismissTimer?.invalidate()
        dismissTimer = nil
        isCountdownPaused = false
        layer?.removeAllAnimations()
        progressArcLayer.removeAllAnimations()
        progressArcLayer.speed = 1.0
        progressArcLayer.timeOffset = 0.0
        progressArcLayer.beginTime = 0.0

        currentMessage = message
        currentSymbolName = symbolName
        pendingAction = onAction
        isShowing = true
        remainingDuration = max(0.1, duration)

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        messageLabel.stringValue = message
        setAccessibilityLabel(message)

        if let actionTitle, !actionTitle.isEmpty {
            actionButton.title = actionTitle
            actionButton.isHidden = false
            actionButton.setAccessibilityLabel(actionTitle)
            actionButton.invalidateIntrinsicContentSize()
        } else {
            actionButton.title = ""
            actionButton.isHidden = true
        }

        isHidden = false
        invalidateIntrinsicContentSize()
        refreshAppearance()
        updateRingPath()

        // Entry Animation (Blueprint Section 2.1 #10)
        if ShelfMotion.isInstantHeadless {
            alphaValue = 1.0
            layer?.opacity = 1.0
            layer?.transform = CATransform3DIdentity
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressArcLayer.strokeEnd = offscreenPreviewMode ? 0.72 : 1.0
            CATransaction.commit()
        } else if ShelfMotion.reduceMotion {
            alphaValue = 1.0
            layer?.transform = CATransform3DIdentity
            let fade = ShelfMotion.makeBasic(
                keyPath: "opacity",
                duration: 0.10,
                timingFunction: CAMediaTimingFunction(name: .easeOut)
            )
            fade.fromValue = 0.0
            fade.toValue = 1.0
            layer?.opacity = 1.0
            layer?.add(fade, forKey: Self.entryAnimationKey)
            startRingAnimation(from: 1.0, duration: remainingDuration)
        } else {
            alphaValue = 1.0
            if let rootLayer = layer {
                let startTransform = ShelfMotion.centeredTransform(for: rootLayer, scale: 0.96, translateY: 10.0)
                let spring = ShelfMotion.makeSpring(keyPath: "transform", mass: 1.0, stiffness: 380, damping: 26)
                spring.fromValue = NSValue(caTransform3D: startTransform)
                spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)

                let fade = ShelfMotion.makeBasic(
                    keyPath: "opacity",
                    duration: 0.14,
                    timingFunction: CAMediaTimingFunction(name: .easeOut)
                )
                fade.fromValue = 0.0
                fade.toValue = 1.0

                rootLayer.transform = CATransform3DIdentity
                rootLayer.opacity = 1.0
                rootLayer.add(spring, forKey: Self.entryAnimationKey)
                rootLayer.add(fade, forKey: "quickshelf.toast.entryFade")
            }
            startRingAnimation(from: 1.0, duration: remainingDuration)
        }

        scheduleAutoDismiss(after: remainingDuration, generation: generation)
    }

    public func dismissImmediately() {
        animationGeneration &+= 1
        dismissTimer?.invalidate()
        dismissTimer = nil
        isCountdownPaused = false

        layer?.removeAllAnimations()
        progressArcLayer.removeAllAnimations()
        progressArcLayer.speed = 1.0
        progressArcLayer.timeOffset = 0.0
        progressArcLayer.beginTime = 0.0

        let wasShowing = isShowing
        isShowing = false
        pendingAction = nil
        isHidden = true

        if wasShowing {
            onDismissed?()
        }
    }

    /// Deterministically exercises hover pause/resume in headless unit tests.
    public func setHoverPausedForTesting(_ paused: Bool) {
        if paused {
            pauseCountdown()
        } else {
            resumeCountdown()
        }
    }

    // MARK: - Countdown & Hover Pause/Resume

    private func startRingAnimation(from startValue: CGFloat, duration: TimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressArcLayer.removeAnimation(forKey: Self.ringAnimationKey)
        progressArcLayer.speed = 1.0
        progressArcLayer.timeOffset = 0.0
        progressArcLayer.beginTime = 0.0
        progressArcLayer.strokeEnd = 0.0
        CATransaction.commit()

        let ringAnim = ShelfMotion.makeBasic(
            keyPath: "strokeEnd",
            duration: duration,
            timingFunction: CAMediaTimingFunction(name: .linear)
        )
        ringAnim.fromValue = startValue
        ringAnim.toValue = 0.0
        progressArcLayer.add(ringAnim, forKey: Self.ringAnimationKey)
    }

    private func scheduleAutoDismiss(after interval: TimeInterval, generation: UInt64) {
        dismissTimer?.invalidate()
        countdownStartTime = ProcessInfo.processInfo.systemUptime
        remainingDuration = max(0.05, interval)

        dismissTimer = Timer.scheduledTimer(withTimeInterval: remainingDuration, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isShowing, self.animationGeneration == generation else { return }
                self.animateExitAndDismiss(generation: generation)
            }
        }
    }

    private func pauseCountdown() {
        guard isShowing, !isCountdownPaused else { return }
        isCountdownPaused = true

        let elapsed = ProcessInfo.processInfo.systemUptime - countdownStartTime
        remainingDuration = max(0.15, remainingDuration - elapsed)

        dismissTimer?.invalidate()
        dismissTimer = nil

        if !ShelfMotion.isInstantHeadless {
            let pausedTime = progressArcLayer.convertTime(CACurrentMediaTime(), from: nil)
            progressArcLayer.speed = 0.0
            progressArcLayer.timeOffset = pausedTime
        }
    }

    private func resumeCountdown() {
        guard isShowing, isCountdownPaused else { return }
        isCountdownPaused = false
        let generation = animationGeneration

        if !ShelfMotion.isInstantHeadless {
            let pausedTime = progressArcLayer.timeOffset
            progressArcLayer.speed = 1.0
            progressArcLayer.timeOffset = 0.0
            progressArcLayer.beginTime = 0.0
            let timeSincePause = progressArcLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            progressArcLayer.beginTime = timeSincePause
        }

        scheduleAutoDismiss(after: remainingDuration, generation: generation)
    }

    private func animateExitAndDismiss(generation: UInt64) {
        guard isShowing, animationGeneration == generation else { return }
        dismissTimer?.invalidate()
        dismissTimer = nil

        if ShelfMotion.isInstantHeadless {
            dismissImmediately()
            return
        }

        let duration: TimeInterval = ShelfMotion.reduceMotion ? 0.10 : 0.16
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationGeneration == generation else { return }
                self.dismissImmediately()
            }
        }

        let fade = ShelfMotion.makeBasic(
            keyPath: "opacity",
            duration: duration,
            timingFunction: ShelfMotion.popOutEaseIn
        )
        fade.fromValue = layer?.presentation()?.opacity ?? 1.0
        fade.toValue = 0.0
        layer?.opacity = 0.0
        layer?.add(fade, forKey: Self.exitAnimationKey)

        if !ShelfMotion.reduceMotion, let rootLayer = layer {
            let endTransform = ShelfMotion.centeredTransform(for: rootLayer, scale: 0.96, translateY: 6.0)
            let slide = ShelfMotion.makeBasic(
                keyPath: "transform",
                duration: duration,
                timingFunction: ShelfMotion.popOutEaseIn
            )
            slide.fromValue = NSValue(caTransform3D: rootLayer.presentation()?.transform ?? rootLayer.transform)
            slide.toValue = NSValue(caTransform3D: endTransform)
            rootLayer.transform = endTransform
            rootLayer.add(slide, forKey: "quickshelf.toast.exitSlide")
        }

        CATransaction.commit()
    }

    // MARK: - Actions & Tracking

    @objc private func handleActionButtonClicked() {
        let action = pendingAction
        dismissImmediately()
        action?()
        onActionTapped?()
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
        pauseCountdown()
    }

    public override func mouseExited(with event: NSEvent) {
        resumeCountdown()
    }

    public override func layout() {
        super.layout()
        updateRingPath()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceView.refreshAppearance()
        refreshAppearance()
    }

    // MARK: - Styling Helpers

    private func accentForCurrentSymbol() -> NSColor {
        let lower = currentSymbolName.lowercased()
        if lower.contains("exclamation") || lower.contains("xmark") || lower.contains("trash") {
            return .systemRed
        }
        if lower.contains("checkmark") {
            return .systemGreen
        }
        return .controlAccentColor
    }

    private func refreshAppearance() {
        let appearance = effectiveAppearance
        let iconAccent = ShelfColorPalette.resolve(accentForCurrentSymbol(), in: appearance)
        iconView.contentTintColor = iconAccent

        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        let controlAccent = ShelfColorPalette.resolve(.controlAccentColor, in: appearance)
        let actionForeground = isDark
            ? NSColor(srgbRed: 0.45, green: 0.78, blue: 1.0, alpha: 1.0)
            : controlAccent
        let centeredParagraph = NSMutableParagraphStyle()
        centeredParagraph.alignment = .center
        actionButton.contentTintColor = actionForeground
        actionButton.attributedTitle = NSAttributedString(
            string: actionButton.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.0, weight: .semibold),
                .foregroundColor: actionForeground,
                .paragraphStyle: centeredParagraph
            ]
        )
        actionButton.layer?.backgroundColor = controlAccent.withAlphaComponent(isDark ? 0.22 : 0.14).cgColor

        let trackColor = ShelfColorPalette.resolve(.tertiaryLabelColor, in: appearance).withAlphaComponent(0.30)
        ringTrackLayer.strokeColor = trackColor.cgColor
        progressArcLayer.strokeColor = iconAccent.cgColor
    }

    private func updateRingPath() {
        let size: CGFloat = 16.0
        let center = CGPoint(x: size / 2.0, y: size / 2.0)
        let radius: CGFloat = 6.25

        // Clockwise circular arc starting at 12 o'clock (pi/2 in non-flipped AppKit CG coordinates)
        let path = CGMutablePath()
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .pi / 2.0,
            endAngle: .pi / 2.0 - (.pi * 2.0),
            clockwise: true
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringTrackLayer.frame = CGRect(x: 0, y: 0, width: size, height: size)
        ringTrackLayer.path = path
        progressArcLayer.frame = CGRect(x: 0, y: 0, width: size, height: size)
        progressArcLayer.path = path
        CATransaction.commit()
    }
}

@MainActor
private final class ToastActionPillButton: NonMovableControlButton {
    override var alignmentRectInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override var intrinsicContentSize: NSSize {
        let font = self.font ?? NSFont.systemFont(ofSize: 11.0, weight: .semibold)
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        return NSSize(width: max(36, textWidth + 16), height: 22)
    }
}
