import AppKit
import QuartzCore
import QuickShelfCore

@MainActor
public enum ShelfMotion {
    // MARK: - Animation Keys
    public static let popInScaleKey = "quickshelf.motion.popIn"
    public static let popInOpacityKey = "quickshelf.motion.popInOpacity"
    public static let popOutTransformKey = "quickshelf.motion.popOut"
    public static let popOutOpacityKey = "quickshelf.motion.popOutOpacity"
    public static let dropHoverKey = "quickshelf.motion.dropHover"
    public static let dropSettleCardKey = "quickshelf.motion.dropSettleCard"
    public static let dropSettleCardOpacityKey = "quickshelf.motion.dropSettleCardOpacity"
    public static let dropSettleBadgeKey = "quickshelf.motion.dropSettleBadge"
    public static let grabberPulseKey = "quickshelf.motion.grabberPulse"
    public static let dragDimOpacityKey = "quickshelf.motion.dragDimOpacity"

    // MARK: - ProMotion 120Hz Frame Rate Ranges

    /// Explicit high-refresh-rate request for interactive springs, drags, window resizes, and marquee motion
    /// on Apple ProMotion 120Hz displays (macOS adaptive refresh rate otherwise defaults CAAnimations to 60Hz).
    public static let proMotionFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)

    /// Power-conscious refresh range for slow ambient breathing pulses (grabber bar, idle glow).
    public static let ambientFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)

    /// User-facing Settings toggle ("Reduce animations") applied alongside macOS Reduce Motion.
    public static var userReduceAnimations: Bool = false

    /// Optional test override to verify Reduce Motion behavior deterministically without mutating OS settings.
    public static var reduceMotionOverrideForTesting: Bool? = nil

    public static var reduceMotion: Bool {
        reduceMotionOverrideForTesting ?? (userReduceAnimations || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    public static var isInstantHeadless: Bool {
        HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    public static var shouldAnimate: Bool {
        !isInstantHeadless && !reduceMotion
    }

    /// Applies ProMotion 120Hz (interactive) or 60Hz (ambient) frame-rate pacing to any Core Animation object.
    @discardableResult
    public static func applyProMotionFrameRate<A: CAAnimation>(_ animation: A, ambient: Bool = false) -> A {
        animation.preferredFrameRateRange = ambient ? ambientFrameRateRange : proMotionFrameRateRange
        return animation
    }

    // MARK: - Curve Factories (Dropover Blueprint Section 2.1 — 120Hz ProMotion)

    public static func makeSpring(
        keyPath: String,
        mass: CGFloat = 1.0,
        stiffness: CGFloat,
        damping: CGFloat,
        initialVelocity: CGFloat = 0.0
    ) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.mass = mass
        spring.stiffness = stiffness
        spring.damping = damping
        spring.initialVelocity = initialVelocity
        spring.duration = spring.settlingDuration
        spring.preferredFrameRateRange = proMotionFrameRateRange
        return spring
    }

    public static func makeBasic(
        keyPath: String,
        duration: TimeInterval,
        timingFunction: CAMediaTimingFunction? = nil,
        ambient: Bool = false
    ) -> CABasicAnimation {
        let anim = CABasicAnimation(keyPath: keyPath)
        anim.duration = duration
        anim.timingFunction = timingFunction
        anim.preferredFrameRateRange = ambient ? ambientFrameRateRange : proMotionFrameRateRange
        return anim
    }

    public static var fastOutSpringEase: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    public static var popOutEaseIn: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
    }

    /// Computes a scale/translate transform centered on the layer's visual center,
    /// working cleanly regardless of whether `layer.anchorPoint` is `(0, 0)` (AppKit default) or `(0.5, 0.5)`.
    public static func centeredTransform(
        for layer: CALayer,
        scale: CGFloat,
        translateY: CGFloat = 0.0
    ) -> CATransform3D {
        let bounds = layer.bounds
        guard bounds.width > 0, bounds.height > 0 else {
            var fallback = CATransform3DMakeTranslation(0, translateY, 0)
            fallback = CATransform3DScale(fallback, scale, scale, 1.0)
            return fallback
        }
        let anchorX = bounds.width * layer.anchorPoint.x
        let anchorY = bounds.height * layer.anchorPoint.y
        let offsetX = bounds.midX - anchorX
        let offsetY = bounds.midY - anchorY

        var transform = CATransform3DIdentity
        transform = CATransform3DTranslate(transform, offsetX, offsetY + translateY, 0)
        transform = CATransform3DScale(transform, scale, scale, 1.0)
        transform = CATransform3DTranslate(transform, -offsetX, -offsetY, 0)
        return transform
    }

    // MARK: - Analytical 1D Spring Solver (Unconditionally Stable at Any Refresh Rate)

    public struct SpringState: Sendable, Equatable {
        public var value: CGFloat
        public var velocity: CGFloat

        public init(value: CGFloat, velocity: CGFloat = 0) {
            self.value = value
            self.velocity = velocity
        }
    }

    /// Closed-form damped harmonic oscillator step (mass = 1.0).
    /// Unconditionally stable for 60Hz, 120Hz ProMotion, 240Hz, or frame-hitch recovery.
    public static func stepAnalyticalSpring(
        state: SpringState,
        target: CGFloat,
        stiffness: CGFloat,
        damping: CGFloat,
        dt: TimeInterval
    ) -> SpringState {
        guard dt > 0, stiffness > 0, state.value.isFinite, state.velocity.isFinite, target.isFinite else {
            return state
        }
        let clampedDT = CGFloat(min(max(dt, 1.0 / 300.0), 1.0 / 24.0))
        let x0 = state.value - target
        let v0 = state.velocity
        let omega = sqrt(stiffness)
        let zeta = damping / (2.0 * omega)

        if abs(zeta - 1.0) < 1e-4 {
            // Critically damped
            let decay = exp(-omega * clampedDT)
            let a = x0
            let b = v0 + omega * x0
            let xNew = target + decay * (a + b * clampedDT)
            let vNew = decay * (v0 - omega * b * clampedDT)
            return SpringState(value: xNew, velocity: vNew)
        } else if zeta < 1.0 {
            // Underdamped
            let omegaD = omega * sqrt(max(1e-6, 1.0 - zeta * zeta))
            let decay = exp(-zeta * omega * clampedDT)
            let cosVal = cos(omegaD * clampedDT)
            let sinVal = sin(omegaD * clampedDT)
            let b = (v0 + zeta * omega * x0) / omegaD
            let xNew = target + decay * (x0 * cosVal + b * sinVal)
            let vNew = decay * ((b * omegaD - x0 * zeta * omega) * cosVal - (x0 * omegaD + b * zeta * omega) * sinVal)
            return SpringState(value: xNew, velocity: vNew)
        } else {
            // Overdamped
            let s = sqrt(max(1e-6, zeta * zeta - 1.0))
            let r1 = -omega * (zeta - s)
            let r2 = -omega * (zeta + s)
            let denom = r2 - r1
            guard abs(denom) > 1e-6 else {
                return SpringState(value: target, velocity: 0)
            }
            let c2 = (v0 - r1 * x0) / denom
            let c1 = x0 - c2
            let e1 = exp(r1 * clampedDT)
            let e2 = exp(r2 * clampedDT)
            let xNew = target + c1 * e1 + c2 * e2
            let vNew = c1 * r1 * e1 + c2 * r2 * e2
            return SpringState(value: xNew, velocity: vNew)
        }
    }

    // MARK: - 1. Shelf Pop-In (Spawn — 120Hz Spring)

    public static func animatePopIn(layer: CALayer, completion: (() -> Void)? = nil) {
        layer.removeAnimation(forKey: popOutTransformKey)
        layer.removeAnimation(forKey: popOutOpacityKey)

        if isInstantHeadless {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: popInScaleKey)
            layer.removeAnimation(forKey: popInOpacityKey)
            layer.transform = CATransform3DIdentity
            layer.opacity = 1.0
            CATransaction.commit()
            completion?()
            return
        }

        if reduceMotion {
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                completion?()
            }
            let fade = makeBasic(
                keyPath: "opacity",
                duration: 0.10,
                timingFunction: CAMediaTimingFunction(name: .easeOut)
            )
            fade.fromValue = 0.0
            fade.toValue = 1.0
            layer.transform = CATransform3DIdentity
            layer.opacity = 1.0
            layer.add(fade, forKey: popInOpacityKey)
            CATransaction.commit()
            return
        }

        let startTransform = centeredTransform(for: layer, scale: 0.82, translateY: -8.0)

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            completion?()
        }

        let spring = makeSpring(
            keyPath: "transform",
            mass: 1.0,
            stiffness: 380,
            damping: 24,
            initialVelocity: 1.8
        )
        spring.fromValue = NSValue(caTransform3D: startTransform)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)

        let opacity = makeBasic(
            keyPath: "opacity",
            duration: 0.13,
            timingFunction: CAMediaTimingFunction(name: .easeOut)
        )
        opacity.fromValue = 0.0
        opacity.toValue = 1.0

        layer.transform = CATransform3DIdentity
        layer.opacity = 1.0
        layer.add(spring, forKey: popInScaleKey)
        layer.add(opacity, forKey: popInOpacityKey)
        CATransaction.commit()
    }

    // MARK: - 2. Shelf Pop-Out (Dismiss — 120Hz)

    public static func animatePopOut(layer: CALayer, completion: (() -> Void)? = nil) {
        layer.removeAnimation(forKey: popInScaleKey)
        layer.removeAnimation(forKey: popInOpacityKey)

        let targetTransform = centeredTransform(for: layer, scale: 0.86, translateY: 0.0)

        if isInstantHeadless {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: popOutTransformKey)
            layer.removeAnimation(forKey: popOutOpacityKey)
            layer.transform = reduceMotion ? CATransform3DIdentity : targetTransform
            layer.opacity = 0.0
            CATransaction.commit()
            completion?()
            return
        }

        if reduceMotion {
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                completion?()
            }
            let fade = makeBasic(
                keyPath: "opacity",
                duration: 0.09,
                timingFunction: CAMediaTimingFunction(name: .easeIn)
            )
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0.0
            layer.opacity = 0.0
            layer.add(fade, forKey: popOutOpacityKey)
            CATransaction.commit()
            return
        }

        CATransaction.begin()
        CATransaction.setCompletionBlock {
            completion?()
        }

        let fromTransform = layer.presentation()?.transform ?? layer.transform
        let scaleOut = makeBasic(keyPath: "transform", duration: 0.15, timingFunction: popOutEaseIn)
        scaleOut.fromValue = NSValue(caTransform3D: fromTransform)
        scaleOut.toValue = NSValue(caTransform3D: targetTransform)

        let fadeOut = makeBasic(keyPath: "opacity", duration: 0.15, timingFunction: popOutEaseIn)
        fadeOut.fromValue = layer.presentation()?.opacity ?? layer.opacity
        fadeOut.toValue = 0.0

        layer.transform = targetTransform
        layer.opacity = 0.0
        layer.add(scaleOut, forKey: popOutTransformKey)
        layer.add(fadeOut, forKey: popOutOpacityKey)
        CATransaction.commit()
    }

    // MARK: - 3. Drag-Hover Magnetic Scale (120Hz Spring)

    public static func animateDropHover(layer: CALayer, targeted: Bool) {
        let targetTransform = targeted
            ? centeredTransform(for: layer, scale: 1.03, translateY: 0.0)
            : CATransform3DIdentity

        if isInstantHeadless || reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: dropHoverKey)
            layer.transform = reduceMotion ? CATransform3DIdentity : targetTransform
            CATransaction.commit()
            return
        }

        let fromTransform = layer.presentation()?.transform ?? layer.transform
        let spring = makeSpring(
            keyPath: "transform",
            mass: 1.0,
            stiffness: targeted ? 420 : 360,
            damping: targeted ? 22 : 26
        )
        spring.fromValue = NSValue(caTransform3D: fromTransform)
        spring.toValue = NSValue(caTransform3D: targetTransform)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = targetTransform
        layer.add(spring, forKey: dropHoverKey)
        CATransaction.commit()
    }

    // MARK: - 4. Item Drop-In Settle + Badge Pop (120Hz Spring)

    public static func animateDropSettle(topCardLayer: CALayer, badgeLayer: CALayer?) {
        if isInstantHeadless {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            topCardLayer.removeAnimation(forKey: dropSettleCardKey)
            topCardLayer.removeAnimation(forKey: dropSettleCardOpacityKey)
            topCardLayer.opacity = 1.0
            badgeLayer?.removeAnimation(forKey: dropSettleBadgeKey)
            badgeLayer?.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }

        if reduceMotion {
            let fade = makeBasic(
                keyPath: "opacity",
                duration: 0.10,
                timingFunction: CAMediaTimingFunction(name: .easeOut)
            )
            fade.fromValue = 0.65
            fade.toValue = 1.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            topCardLayer.opacity = 1.0
            topCardLayer.add(fade, forKey: dropSettleCardOpacityKey)
            badgeLayer?.transform = CATransform3DIdentity
            CATransaction.commit()
            return
        }

        let endCardTransform = topCardLayer.transform
        let startCardTransform = CATransform3DConcat(
            centeredTransform(for: topCardLayer, scale: 1.18),
            endCardTransform
        )

        let cardSpring = makeSpring(keyPath: "transform", mass: 1.0, stiffness: 340, damping: 20)
        cardSpring.fromValue = NSValue(caTransform3D: startCardTransform)
        cardSpring.toValue = NSValue(caTransform3D: endCardTransform)

        let cardFade = makeBasic(
            keyPath: "opacity",
            duration: 0.14,
            timingFunction: CAMediaTimingFunction(name: .easeOut)
        )
        cardFade.fromValue = 0.65
        cardFade.toValue = 1.0

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        topCardLayer.opacity = 1.0
        topCardLayer.add(cardSpring, forKey: dropSettleCardKey)
        topCardLayer.add(cardFade, forKey: dropSettleCardOpacityKey)

        if let badgeLayer {
            let startBadge = centeredTransform(for: badgeLayer, scale: 0.55)
            let badgeSpring = makeSpring(keyPath: "transform", mass: 1.0, stiffness: 460, damping: 18)
            badgeSpring.fromValue = NSValue(caTransform3D: startBadge)
            badgeSpring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            badgeLayer.transform = CATransform3DIdentity
            badgeLayer.add(badgeSpring, forKey: dropSettleBadgeKey)
        }
        CATransaction.commit()
    }

    // MARK: - 5. Drag-Out UI Chrome Dimming (120Hz Layer Opacity)

    public static func animateDragOutDimming(views: [NSView], dimmed: Bool) {
        let targetAlpha: CGFloat = dimmed ? 0.28 : 1.0
        if isInstantHeadless {
            for view in views {
                view.alphaValue = targetAlpha
            }
            return
        }

        let duration: TimeInterval = reduceMotion ? 0.10 : (dimmed ? 0.14 : 0.18)
        let targetOpacity = Float(targetAlpha)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in views {
            view.wantsLayer = true
            if let layer = view.layer {
                let fromOpacity = layer.presentation()?.opacity ?? layer.opacity
                let anim = makeBasic(
                    keyPath: "opacity",
                    duration: duration,
                    timingFunction: CAMediaTimingFunction(name: .easeOut)
                )
                anim.fromValue = fromOpacity
                anim.toValue = targetOpacity
                view.alphaValue = targetAlpha
                layer.opacity = targetOpacity
                layer.add(anim, forKey: dragDimOpacityKey)
            } else {
                view.alphaValue = targetAlpha
            }
        }
        CATransaction.commit()
    }

    // MARK: - 6. True 120Hz ProMotion CADisplayLink Spring Window Frame Animator

    private static var activeWindowDrivers: [ObjectIdentifier: WindowFrameSpringDriver] = [:]

    /// Exposed for headless unit/memory tests to confirm zero leaked CADisplayLinks.
    internal static var activeWindowAnimationCount: Int {
        activeWindowDrivers.count
    }

    /// Cancels any active 120Hz display-link frame animation on `window` immediately without invoking stale completion.
    public static func cancelWindowFrameAnimation(for window: NSWindow) {
        let key = ObjectIdentifier(window)
        if let driver = activeWindowDrivers.removeValue(forKey: key) {
            driver.cancel()
        }
    }

    /// Animates `window` to `frame` using a VSync-locked 120Hz `CADisplayLink` analytical spring solver
    /// with seamless velocity-preserving mid-flight retargeting (replaces AppKit's ~60Hz `window.animator().setFrame`).
    public static func animateWindowFrame(
        _ window: NSWindow,
        to frame: NSRect,
        duration: TimeInterval,
        dampingFraction: CGFloat = 0.90,
        completion: (() -> Void)? = nil
    ) {
        let key = ObjectIdentifier(window)

        if isInstantHeadless || reduceMotion || duration <= 0 {
            cancelWindowFrameAnimation(for: window)
            window.setFrame(frame, display: !isInstantHeadless)
            completion?()
            return
        }

        let response = max(0.14, duration * 1.05)
        let omega = (2.0 * CGFloat.pi) / CGFloat(response)
        let stiffness = omega * omega
        let clampedDampingFraction = min(max(dampingFraction, 0.72), 1.05)
        let damping = 2.0 * clampedDampingFraction * omega

        if let existing = activeWindowDrivers[key], existing.isActive {
            existing.retarget(
                to: frame,
                stiffness: stiffness,
                damping: damping,
                completion: completion
            )
            return
        }

        let driver = WindowFrameSpringDriver(
            window: window,
            targetFrame: frame,
            stiffness: stiffness,
            damping: damping,
            completion: completion,
            onFinished: { [key] in
                activeWindowDrivers.removeValue(forKey: key)
            }
        )
        activeWindowDrivers[key] = driver
        driver.start()
    }

    // MARK: - 7. Key-Window Pulsing Grabber Bar (Power-Aware Ambient 60Hz)

    public static func applyGrabberPulse(to layer: CALayer, isKeyWindow: Bool) {
        if !isKeyWindow {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: grabberPulseKey)
            layer.opacity = 0.30
            CATransaction.commit()
            return
        }

        if isInstantHeadless || reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: grabberPulseKey)
            layer.opacity = 0.85
            CATransaction.commit()
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 0.85
        if layer.animation(forKey: grabberPulseKey) == nil {
            let pulse = makeBasic(
                keyPath: "opacity",
                duration: 1.4,
                timingFunction: CAMediaTimingFunction(name: .easeInEaseOut),
                ambient: true
            )
            pulse.fromValue = 0.45
            pulse.toValue = 0.95
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            layer.add(pulse, forKey: grabberPulseKey)
        }
        CATransaction.commit()
    }
}

// MARK: - VSync-Locked 120Hz CADisplayLink Window Spring Driver

@MainActor
private final class WindowFrameSpringDriver: NSObject {
    private weak var window: NSWindow?
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var elapsed: CFTimeInterval = 0

    private var xState: ShelfMotion.SpringState
    private var yState: ShelfMotion.SpringState
    private var wState: ShelfMotion.SpringState
    private var hState: ShelfMotion.SpringState

    private var targetFrame: NSRect
    private var stiffness: CGFloat
    private var damping: CGFloat
    private var completion: (() -> Void)?
    private let onFinished: @MainActor () -> Void

    private(set) var isActive: Bool = false

    private static let positionEpsilon: CGFloat = 0.25
    private static let velocityEpsilon: CGFloat = 2.0
    private static let maxAnimationDuration: CFTimeInterval = 1.25

    init(
        window: NSWindow,
        targetFrame: NSRect,
        stiffness: CGFloat,
        damping: CGFloat,
        completion: (() -> Void)?,
        onFinished: @escaping @MainActor () -> Void
    ) {
        self.window = window
        let current = window.frame
        self.xState = ShelfMotion.SpringState(value: current.origin.x)
        self.yState = ShelfMotion.SpringState(value: current.origin.y)
        self.wState = ShelfMotion.SpringState(value: current.size.width)
        self.hState = ShelfMotion.SpringState(value: current.size.height)
        self.targetFrame = targetFrame
        self.stiffness = stiffness
        self.damping = damping
        self.completion = completion
        self.onFinished = onFinished
        super.init()
    }

    func start() {
        guard let window else {
            finish(applyFinalFrame: false, runCompletion: false)
            return
        }
        isActive = true
        lastTimestamp = 0
        elapsed = 0

        let link = window.displayLink(target: self, selector: #selector(handleDisplayTick(_:)))
        link.preferredFrameRateRange = ShelfMotion.proMotionFrameRateRange
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func retarget(
        to newFrame: NSRect,
        stiffness: CGFloat,
        damping: CGFloat,
        completion: (() -> Void)?
    ) {
        // Preserve live spring velocity for seamless interruptible motion
        self.targetFrame = newFrame
        self.stiffness = stiffness
        self.damping = damping
        self.completion = completion
        self.elapsed = 0
    }

    func cancel() {
        isActive = false
        displayLink?.invalidate()
        displayLink = nil
        completion = nil
    }

    @objc private func handleDisplayTick(_ link: CADisplayLink) {
        guard isActive, let window else {
            finish(applyFinalFrame: false, runCompletion: false)
            return
        }

        let dt: TimeInterval
        if lastTimestamp <= 0 {
            let expectedStep = link.targetTimestamp - link.timestamp
            dt = (expectedStep > 0 && expectedStep < 0.05) ? expectedStep : (1.0 / 120.0)
        } else {
            let rawDT = link.timestamp - lastTimestamp
            dt = (rawDT > 0) ? min(rawDT, 1.0 / 24.0) : (1.0 / 120.0)
        }
        lastTimestamp = link.timestamp
        elapsed += dt

        xState = ShelfMotion.stepAnalyticalSpring(state: xState, target: targetFrame.origin.x, stiffness: stiffness, damping: damping, dt: dt)
        yState = ShelfMotion.stepAnalyticalSpring(state: yState, target: targetFrame.origin.y, stiffness: stiffness, damping: damping, dt: dt)
        wState = ShelfMotion.stepAnalyticalSpring(state: wState, target: targetFrame.size.width, stiffness: stiffness, damping: damping, dt: dt)
        hState = ShelfMotion.stepAnalyticalSpring(state: hState, target: targetFrame.size.height, stiffness: stiffness, damping: damping, dt: dt)

        let settled =
            abs(xState.value - targetFrame.origin.x) <= Self.positionEpsilon &&
            abs(yState.value - targetFrame.origin.y) <= Self.positionEpsilon &&
            abs(wState.value - targetFrame.size.width) <= Self.positionEpsilon &&
            abs(hState.value - targetFrame.size.height) <= Self.positionEpsilon &&
            abs(xState.velocity) <= Self.velocityEpsilon &&
            abs(yState.velocity) <= Self.velocityEpsilon &&
            abs(wState.velocity) <= Self.velocityEpsilon &&
            abs(hState.velocity) <= Self.velocityEpsilon

        if settled || elapsed >= Self.maxAnimationDuration {
            finish(applyFinalFrame: true, runCompletion: true)
            return
        }

        let nextFrame = NSRect(
            x: xState.value,
            y: yState.value,
            width: max(1.0, wState.value),
            height: max(1.0, hState.value)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        window.setFrame(nextFrame, display: false)
        CATransaction.commit()
    }

    private func finish(applyFinalFrame: Bool, runCompletion: Bool) {
        isActive = false
        displayLink?.invalidate()
        displayLink = nil

        if applyFinalFrame, let window {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            window.setFrame(targetFrame, display: true)
            CATransaction.commit()
        }

        let callback = completion
        completion = nil
        onFinished()
        if runCompletion {
            callback?()
        }
    }
}
