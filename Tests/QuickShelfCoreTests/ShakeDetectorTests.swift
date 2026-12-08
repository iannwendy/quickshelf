import CoreGraphics
import Foundation
import Testing
@testable import QuickShelfCore

@Suite("ShakeDetector Tests")
@MainActor
struct ShakeDetectorTests {
    private func makeSamples(
        points: [(CGFloat, CGFloat, TimeInterval)],
        isLeftButtonDown: Bool = true,
        isDragActive: Bool = true
    ) -> [ShakeSample] {
        points.map { x, y, t in
            ShakeSample(
                location: CGPoint(x: x, y: y),
                timestamp: t,
                isLeftButtonDown: isLeftButtonDown,
                isDragActive: isDragActive
            )
        }
    }

    @Test("Triggers within <= 300ms on horizontal shake while dragging")
    func horizontalShakeTriggersUnder300ms() {
        let detector = ShakeDetector()
        let samples = makeSamples(points: [
            (200, 300, 1.00),
            (280, 302, 1.05),
            (195, 298, 1.10),
            (285, 301, 1.15),
            (190, 299, 1.20)
        ])

        var triggerResult: ShakeTriggerResult = .none
        for sample in samples {
            let result = detector.process(sample)
            if case .triggered = result {
                triggerResult = result
                break
            }
        }

        guard case .triggered(let location, let latency, let reversals) = triggerResult else {
            Issue.record("Expected horizontal shake to trigger")
            return
        }
        #expect(latency <= 0.30)
        #expect(reversals >= 3)
        #expect(location.y >= 295 && location.y <= 305)
    }

    @Test("Triggers within <= 300ms on vertical shake while dragging")
    func verticalShakeTriggersUnder300ms() {
        let detector = ShakeDetector()
        let samples = makeSamples(points: [
            (500, 400, 2.00),
            (502, 475, 2.05),
            (498, 395, 2.10),
            (501, 480, 2.15),
            (499, 390, 2.20)
        ])

        var triggered = false
        for sample in samples {
            if case .triggered(let at, let latency, let reversals) = detector.process(sample) {
                #expect(latency <= 0.30)
                #expect(reversals >= 3)
                #expect(at == sample.location)
                triggered = true
                break
            }
        }
        #expect(triggered)
    }

    @Test("Triggers within <= 300ms on diagonal shake while dragging")
    func diagonalShakeTriggersUnder300ms() {
        let detector = ShakeDetector()
        let samples = makeSamples(points: [
            (300, 300, 3.00),
            (360, 360, 3.05),
            (295, 295, 3.10),
            (365, 365, 3.15),
            (290, 290, 3.20)
        ])

        var triggered = false
        for sample in samples {
            if case .triggered(_, let latency, let reversals) = detector.process(sample) {
                #expect(latency <= 0.30)
                #expect(reversals >= 3)
                triggered = true
                break
            }
        }
        #expect(triggered)
    }

    @Test("Rejects straight-line drag")
    func straightLineDragDoesNotTrigger() {
        let detector = ShakeDetector()
        for step in 0...15 {
            let t = 1.0 + Double(step) * 0.02
            let x = 100.0 + CGFloat(step) * 40.0
            let result = detector.process(
                ShakeSample(location: CGPoint(x: x, y: 250), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            )
            #expect(result == .none)
        }
    }

    @Test("Rejects smooth circular/curved drag")
    func circularDragDoesNotTrigger() {
        let detector = ShakeDetector()
        let radius: CGFloat = 120
        let center = CGPoint(x: 400, y: 400)
        let steps = 36

        for i in 0...steps {
            let angle = (Double(i) / Double(steps)) * 2.0 * Double.pi
            let x = center.x + radius * CGFloat(cos(angle))
            let y = center.y + radius * CGFloat(sin(angle))
            let t = 1.0 + Double(i) * 0.012
            let result = detector.process(
                ShakeSample(location: CGPoint(x: x, y: y), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            )
            #expect(result == .none)
        }
    }

    @Test("Rejects slow deliberate zig-zag below minAverageSpeed")
    func slowZigZagDoesNotTrigger() {
        let detector = ShakeDetector()
        // Total path ~280pt over 0.42s -> 666pt/s would trigger, so use 40pt segments over 0.44s -> ~363? Wait: make 38pt * 4 = 152pt over 0.65s across window or 40pt * 2.5?
        // Use 36pt peaks inside 0.44s: 4 legs * 36pt = 144pt -> 144 / 0.60 > 0.45 window. Let's make 4 legs * 25pt = 100pt over 0.42s => 238 pt/s (< 260 pt/s) with span 25? Wait minPeakToPeakSpan is 36!
        // With minPeakToPeakSpan = 36: 4 legs of 37pt = 148pt. Wait 148 / 0.44 = 336pt/s. Use custom or test exact speed boundary + default config:
        // Wait: if we space 4 reversals in 0.44s with 37pt span, path is 37*4 = 148 -> speed = 336. To have span >= 36 AND speed < 260 in 0.45s, note 3 reversals need 4 legs, and 4*36 = 144 > 260*0.44 = 114.4!
        // Actually in 0.44s with 114pt max, if 1st leg is 36pt, remaining 3 legs of 24pt = 108pt total -> 108 / 0.44 = 245 pt/s < 260 pt/s, while span is 36pt!
        let samples = makeSamples(points: [
            (200, 200, 1.00),
            (237, 200, 1.11), // +37 (span = 37)
            (213, 200, 1.22), // -24
            (237, 200, 1.33), // +24
            (213, 200, 1.44)  // -24 -> total path = 109pt, elapsed = 0.44s, speed = 247.7 pt/s < 260
        ])

        for sample in samples {
            #expect(detector.process(sample) == .none)
        }
    }

    @Test("Rejects micro-jitter under 22pt")
    func microJitterDoesNotTrigger() {
        let detector = ShakeDetector()
        let samples = makeSamples(points: [
            (300, 300, 1.00),
            (315, 300, 1.03),
            (298, 300, 1.06),
            (314, 300, 1.09),
            (299, 300, 1.12),
            (315, 300, 1.15),
            (298, 300, 1.18)
        ])

        for sample in samples {
            #expect(detector.process(sample) == .none)
        }
    }

    @Test("Rejects mouse movement without left button down")
    func mouseMoveWithoutButtonDownDoesNotTrigger() {
        let detector = ShakeDetector()
        let samples = makeSamples(
            points: [
                (200, 300, 1.00),
                (290, 300, 1.05),
                (190, 300, 1.10),
                (290, 300, 1.15),
                (190, 300, 1.20)
            ],
            isLeftButtonDown: false,
            isDragActive: false
        )

        for sample in samples {
            #expect(detector.process(sample) == .none)
        }
    }

    @Test("Rejects left-button drag when drag session is not active")
    func leftButtonDownWithoutActiveDragDoesNotTrigger() {
        let detector = ShakeDetector()
        let samples = makeSamples(
            points: [
                (200, 300, 1.00),
                (290, 300, 1.05),
                (190, 300, 1.10),
                (290, 300, 1.15),
                (190, 300, 1.20)
            ],
            isLeftButtonDown: true,
            isDragActive: false
        )

        for sample in samples {
            #expect(detector.process(sample) == .none)
        }
    }

    @Test("Enforces cooldown window and recovers after cooldown expires")
    func cooldownPreventsImmediateRetriggerThenAllowsNextShake() {
        let detector = ShakeDetector()
        let firstShake = makeSamples(points: [
            (200, 300, 1.00),
            (290, 300, 1.05),
            (190, 300, 1.10),
            (290, 300, 1.15),
            (190, 300, 1.20)
        ])
        var firstTriggered = false
        for s in firstShake {
            if case .triggered = detector.process(s) {
                firstTriggered = true
            }
        }
        #expect(firstTriggered)

        // Within 0.85s cooldown (1.20 + 0.30 = 1.50 .. 1.70 < 2.05) -> must not trigger
        let duringCooldown = makeSamples(points: [
            (200, 300, 1.50),
            (290, 300, 1.55),
            (190, 300, 1.60),
            (290, 300, 1.65),
            (190, 300, 1.70)
        ])
        for s in duringCooldown {
            #expect(detector.process(s) == .none)
        }

        // After cooldown (t >= 2.06) -> should trigger again
        let afterCooldown = makeSamples(points: [
            (200, 300, 2.10),
            (290, 300, 2.15),
            (190, 300, 2.20),
            (290, 300, 2.25),
            (190, 300, 2.30)
        ])
        var secondTriggered = false
        for s in afterCooldown {
            if case .triggered = detector.process(s) {
                secondTriggered = true
            }
        }
        #expect(secondTriggered)
    }

    @Test("Handles non-monotonic timestamps safely and prunes stale pre-window strokes")
    func nonMonotonicTimestampAndWindowPruning() {
        let detector = ShakeDetector()

        // Stale strokes at t = 1.00..1.10, followed by long gap to t = 1.80 (outside 0.45s window)
        let staleAndLate = makeSamples(points: [
            (200, 300, 1.00),
            (290, 300, 1.05),
            (190, 300, 1.10),
            (290, 300, 1.80),
            (190, 300, 1.85)
        ])
        for s in staleAndLate {
            #expect(detector.process(s) == .none)
        }

        // Non-monotonic backward jump resets cleanly and allows a fresh shake
        let backwardShake = makeSamples(points: [
            (200, 300, 0.50),
            (290, 300, 0.55),
            (190, 300, 0.60),
            (290, 300, 0.65),
            (190, 300, 0.70)
        ])
        var triggered = false
        for s in backwardShake {
            if case .triggered = detector.process(s) {
                triggered = true
            }
        }
        #expect(triggered)

        detector.reset()
        // Immediate shake after reset even at small timestamp triggers cleanly
        let postReset = makeSamples(points: [
            (100, 100, 0.10),
            (190, 100, 0.14),
            (100, 100, 0.18),
            (190, 100, 0.22),
            (100, 100, 0.26)
        ])
        var postResetTriggered = false
        for s in postReset {
            if case .triggered = detector.process(s) {
                postResetTriggered = true
            }
        }
        #expect(postResetTriggered)
    }
}
