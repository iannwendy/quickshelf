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

    // MARK: - Curve Factories (Dropover Blueprint Section 2.1)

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
        return spring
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

    // MARK: - 1. Shelf Pop-In (Spawn)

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
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.0
            fade.toValue = 1.0
            fade.duration = 0.10
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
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

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.0
        opacity.toValue = 1.0
        opacity.duration = 0.13
        opacity.timingFunction = CAMediaTimingFunction(name: .easeOut)

        layer.transform = CATransform3DIdentity
        layer.opacity = 1.0
        layer.add(spring, forKey: popInScaleKey)
        layer.add(opacity, forKey: popInOpacityKey)
        CATransaction.commit()
    }

    // MARK: - 2. Shelf Pop-Out (Dismiss)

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
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
            fade.toValue = 0.0
            fade.duration = 0.09
            fade.timingFunction = CAMediaTimingFunction(name: .easeIn)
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
        let scaleOut = CABasicAnimation(keyPath: "transform")
        scaleOut.fromValue = NSValue(caTransform3D: fromTransform)
        scaleOut.toValue = NSValue(caTransform3D: targetTransform)
        scaleOut.duration = 0.15
        scaleOut.timingFunction = popOutEaseIn

        let fadeOut = CABasicAnimation(keyPath: "opacity")
        fadeOut.fromValue = layer.presentation()?.opacity ?? layer.opacity
        fadeOut.toValue = 0.0
        fadeOut.duration = 0.15
        fadeOut.timingFunction = popOutEaseIn

        layer.transform = targetTransform
        layer.opacity = 0.0
        layer.add(scaleOut, forKey: popOutTransformKey)
        layer.add(fadeOut, forKey: popOutOpacityKey)
        CATransaction.commit()
    }

    // MARK: - 3. Drag-Hover Magnetic Scale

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

    // MARK: - 4. Item Drop-In Settle + Badge Pop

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
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.65
            fade.toValue = 1.0
            fade.duration = 0.10
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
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

        let cardFade = CABasicAnimation(keyPath: "opacity")
        cardFade.fromValue = 0.65
        cardFade.toValue = 1.0
        cardFade.duration = 0.14
        cardFade.timingFunction = CAMediaTimingFunction(name: .easeOut)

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

    // MARK: - 5. Drag-Out UI Chrome Dimming

    public static func animateDragOutDimming(views: [NSView], dimmed: Bool) {
        let targetAlpha: CGFloat = dimmed ? 0.28 : 1.0
        if isInstantHeadless {
            for view in views {
                view.alphaValue = targetAlpha
            }
            return
        }

        let duration: TimeInterval = reduceMotion ? 0.10 : (dimmed ? 0.14 : 0.18)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for view in views {
                view.animator().alphaValue = targetAlpha
            }
        }
    }

    // MARK: - 6. Anchor-Preserving Window Frame Animation (Expand / Collapse / Dock)

    private static var nextCompletionToken: UInt64 = 0
    private static var pendingFrameCompletions: [UInt64: () -> Void] = [:]

    public static func animateWindowFrame(
        _ window: NSWindow,
        to frame: NSRect,
        duration: TimeInterval,
        completion: (() -> Void)? = nil
    ) {
        if isInstantHeadless || reduceMotion || duration <= 0 {
            window.setFrame(frame, display: !isInstantHeadless)
            completion?()
            return
        }

        nextCompletionToken &+= 1
        let token = nextCompletionToken
        if let completion {
            pendingFrameCompletions[token] = completion
        }

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            context.timingFunction = fastOutSpringEase
            context.allowsImplicitAnimation = true
            window.animator().setFrame(frame, display: true)
        }, completionHandler: {
            Task { @MainActor in
                let callback = pendingFrameCompletions.removeValue(forKey: token)
                callback?()
            }
        })
    }

    // MARK: - 7. Key-Window Pulsing Grabber Bar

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
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.45
            pulse.toValue = 0.95
            pulse.duration = 1.4
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(pulse, forKey: grabberPulseKey)
        }
        CATransaction.commit()
    }
}
