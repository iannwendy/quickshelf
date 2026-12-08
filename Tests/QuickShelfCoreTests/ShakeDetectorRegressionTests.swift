import CoreGraphics
import Foundation
import Testing
@testable import QuickShelfCore

@Suite("ShakeDetector Adversarial Regression Tests")
@MainActor
struct ShakeDetectorRegressionTests {
    @Test("Rejects straight-line drag with 10-20pt perpendicular hand/trackpad jitter")
    func straightDragWithPerpendicularJitterDoesNotTrigger() {
        // Reproduces false trigger where forward drag >= minPeakToPeakSpan (36pt)
        // combines with <= 20pt peak-to-peak perpendicular oscillations:
        // each step has hypot(10, 20) = 22.36 >= minSegmentDistance (22.0) and cosTheta = -0.60 <= -0.35.
        let detectorOscillating = ShakeDetector()
        var triggeredOscillating = false
        for step in 0..<20 {
            let x = 100.0 + CGFloat(step) * 10.0
            let y = 300.0 + (step.isMultiple(of: 2) ? 10.0 : -10.0)
            let t = 1.0 + Double(step) * 0.02
            if case .triggered = detectorOscillating.process(
                ShakeSample(location: CGPoint(x: x, y: y), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            ) {
                triggeredOscillating = true
                break
            }
        }
        #expect(!triggeredOscillating, "Straight drag with +-10pt (20pt peak-to-peak) perpendicular jitter must not trigger")

        let detectorOneSided = ShakeDetector()
        var triggeredOneSided = false
        for step in 0..<20 {
            let x = 100.0 + CGFloat(step) * 10.0
            let y = 300.0 + (step.isMultiple(of: 2) ? 20.0 : 0.0)
            let t = 1.0 + Double(step) * 0.02
            if case .triggered = detectorOneSided.process(
                ShakeSample(location: CGPoint(x: x, y: y), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            ) {
                triggeredOneSided = true
                break
            }
        }
        #expect(!triggeredOneSided, "Straight drag with 0..20pt perpendicular jitter must not trigger")
    }

    @Test("Rejects smooth figure-8 drag")
    func figureEightDragDoesNotTrigger() {
        let detector = ShakeDetector()
        let center = CGPoint(x: 500, y: 500)
        for i in 0...80 {
            let theta = (Double(i) / 40.0) * 2.0 * Double.pi
            let x = center.x + 140.0 * CGFloat(sin(theta))
            let y = center.y + 80.0 * CGFloat(sin(2.0 * theta))
            let t = 1.0 + Double(i) * 0.012
            let result = detector.process(
                ShakeSample(location: CGPoint(x: x, y: y), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            )
            #expect(result == .none)
        }
    }

    @Test("Handles duplicate timestamps (dt == 0) without NaN or false trigger")
    func duplicateTimestampsSafe() {
        let detector = ShakeDetector()
        let pts: [CGFloat] = [200, 290, 190, 290, 190]
        for x in pts {
            let result = detector.process(
                ShakeSample(location: CGPoint(x: x, y: 300), timestamp: 5.0, isLeftButtonDown: true, isDragActive: true)
            )
            #expect(result == .none)
        }
    }

    @Test("Enforces exact cooldown boundary at -1ms vs +1ms")
    func exactCooldownBoundary() {
        let detector = ShakeDetector()
        var triggerTime: TimeInterval = 0
        for (x, t) in [(200.0, 1.00), (290.0, 1.04), (190.0, 1.08), (290.0, 1.12), (190.0, 1.16)] as [(CGFloat, TimeInterval)] {
            if case .triggered = detector.process(
                ShakeSample(location: CGPoint(x: x, y: 300), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            ) {
                triggerTime = t
            }
        }
        #expect(triggerTime == 1.16)

        let justBefore = triggerTime + detector.configuration.cooldownDuration - 0.001
        for (idx, x) in [200.0, 290.0, 190.0, 290.0, 190.0].enumerated() as EnumeratedSequence<[CGFloat]> {
            let t = justBefore - Double(4 - idx) * 0.04
            let res = detector.process(
                ShakeSample(location: CGPoint(x: x, y: 300), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            )
            #expect(res == .none)
        }

        let justAfter = triggerTime + detector.configuration.cooldownDuration + 0.001
        var retriggered = false
        for (idx, x) in [200.0, 290.0, 190.0, 290.0, 190.0].enumerated() as EnumeratedSequence<[CGFloat]> {
            let t = justAfter + Double(idx) * 0.04
            if case .triggered = detector.process(
                ShakeSample(location: CGPoint(x: x, y: 300), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            ) {
                retriggered = true
            }
        }
        #expect(retriggered)
    }
}
