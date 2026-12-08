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

    @Test("P0-08: Minor backward HID/systemUptime clock skew (-3ms) does NOT wipe active shake stroke")
    func minorClockSkewPreservesActiveShakeStroke() throws {
        let detector = ShakeDetector()
        // Interleave -3ms out-of-order stale HID events mid-shake
        let stream: [(CGFloat, CGFloat, TimeInterval)] = [
            (200, 300, 10.000),
            (280, 301, 10.050),
            (260, 300, 10.047), // -3ms stale HID sample -> must be ignored without clearing stroke!
            (195, 299, 10.100),
            (220, 300, 10.095), // -5ms stale HID sample -> must be ignored!
            (285, 302, 10.150),
            (190, 298, 10.200)
        ]

        var triggeredLatency: TimeInterval?
        for (x, y, t) in stream {
            if case .triggered(_, let latency, let reversals) = detector.process(
                ShakeSample(location: CGPoint(x: x, y: y), timestamp: t, isLeftButtonDown: true, isDragActive: true)
            ) {
                #expect(reversals >= 3)
                triggeredLatency = latency
                break
            }
        }

        let latency = try #require(triggeredLatency)
        #expect(latency <= 0.30)
    }

    @Test("P0-09: Realistic 42pt Trackpad shake at 60Hz triggers cleanly without peak clipping")
    func trackpad42pt60HzShakeTriggersOnMediumAndHigh() {
        // Sinusoidal 42pt peak-to-peak shake sampled at 60Hz (dt = 1/60s)
        // Frequency 4.5Hz -> 2 full back-and-forth cycles (4 legs, 3 reversals) across 27 frames (~0.43s)
        let dt = 1.0 / 60.0
        var samples: [ShakeSample] = []
        for frame in 0..<27 {
            let t = 2.0 + Double(frame) * dt
            let phase = 2.0 * Double.pi * 4.5 * (Double(frame) * dt)
            let x = 400.0 + 21.0 * CGFloat(1.0 - cos(phase)) // spans exactly 400.0 ... 442.0 (42pt peak-to-peak)
            samples.append(ShakeSample(location: CGPoint(x: x, y: 350.0), timestamp: t, isLeftButtonDown: true, isDragActive: true))
        }

        for sensitivity in [ShakeSensitivity.medium, ShakeSensitivity.high] {
            let detector = ShakeDetector(configuration: sensitivity.shakeConfiguration)
            var triggered = false
            for sample in samples {
                if case .triggered(_, let latency, let reversals) = detector.process(sample) {
                    #expect(latency <= 0.45)
                    #expect(reversals >= 3)
                    triggered = true
                    break
                }
            }
            #expect(triggered, "Expected 42pt 60Hz Trackpad shake to trigger under \(sensitivity.displayName) sensitivity")
        }

        // Low sensitivity (vigorous: minPeakToPeakSpan=48, minReversals=4) rejects a gentle 42pt shake
        let lowDetector = ShakeDetector(configuration: ShakeSensitivity.low.shakeConfiguration)
        for sample in samples {
            #expect(lowDetector.process(sample) == .none)
        }
    }

    @Test("P0-09: 1000Hz gaming mouse stream (450 samples in 0.45s) triggers cleanly in < 5ms CPU time")
    func gamingMouse1000HzPerformanceAndTrigger() {
        let detector = ShakeDetector()
        var samples: [ShakeSample] = []
        samples.reserveCapacity(450)

        // Generate 450 samples at 1000Hz (1ms apart) oscillating smoothly across 80pt at 5Hz
        for i in 0..<450 {
            let t = 5.0 + Double(i) * 0.001
            let phase = 2.0 * Double.pi * 5.0 * (Double(i) * 0.001)
            let x = 500.0 + 40.0 * CGFloat(sin(phase))
            samples.append(ShakeSample(location: CGPoint(x: x, y: 400.0), timestamp: t, isLeftButtonDown: true, isDragActive: true))
        }

        let start = CFAbsoluteTimeGetCurrent()
        var triggered = false
        for sample in samples {
            if case .triggered = detector.process(sample) {
                triggered = true
                break
            }
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        #expect(triggered)
        #expect(elapsedMs < 5.0, "1000Hz mouse stream processing took \(elapsedMs)ms (limit 5ms)")
    }
}
