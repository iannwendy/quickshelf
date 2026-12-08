import CoreGraphics
import Foundation

public struct ShakeSample: Sendable, Equatable {
    public let location: CGPoint
    public let timestamp: TimeInterval // Monotonic seconds (injected for deterministic tests)
    public let isLeftButtonDown: Bool
    public let isDragActive: Bool

    public init(location: CGPoint, timestamp: TimeInterval, isLeftButtonDown: Bool, isDragActive: Bool) {
        self.location = location
        self.timestamp = timestamp
        self.isLeftButtonDown = isLeftButtonDown
        self.isDragActive = isDragActive
    }
}

public enum ShakeTriggerResult: Sendable, Equatable {
    case none
    case triggered(at: CGPoint, latencyFromFirstSample: TimeInterval, reversals: Int)
}

@MainActor
public final class ShakeDetector {
    public var configuration: ShakeConfiguration

    private var samples: [ShakeSample] = []
    private var previousTimestamp: TimeInterval?
    private var lastTriggerTime: TimeInterval?

    public init(configuration: ShakeConfiguration = ShakeConfiguration()) {
        self.configuration = configuration
    }

    public func reset() {
        samples.removeAll(keepingCapacity: true)
        previousTimestamp = nil
        lastTriggerTime = nil
    }

    public func process(_ sample: ShakeSample) -> ShakeTriggerResult {
        if let prev = previousTimestamp, sample.timestamp < prev {
            clearActiveStroke()
            if let lastTrigger = lastTriggerTime, sample.timestamp < lastTrigger {
                lastTriggerTime = nil
            }
        }
        previousTimestamp = sample.timestamp

        if configuration.requireActiveDrag && (!sample.isLeftButtonDown || !sample.isDragActive) {
            clearActiveStroke()
            return .none
        }

        if let lastTrigger = lastTriggerTime,
           (sample.timestamp - lastTrigger) < configuration.cooldownDuration {
            clearActiveStroke()
            return .none
        }

        samples.append(sample)

        let cutoff = sample.timestamp - configuration.windowDuration
        if let firstValidIndex = samples.firstIndex(where: { $0.timestamp >= cutoff }) {
            if firstValidIndex > 0 {
                samples.removeFirst(firstValidIndex)
            }
        } else {
            samples.removeAll(keepingCapacity: true)
        }

        guard samples.count >= 2 else {
            return .none
        }

        let firstSample = samples[0]
        let elapsed = sample.timestamp - firstSample.timestamp
        guard elapsed > 0 else {
            return .none
        }

        var minX = firstSample.location.x
        var maxX = minX
        var minY = firstSample.location.y
        var maxY = minY
        var totalPathLength: CGFloat = 0
        var anchors: [CGPoint] = [firstSample.location]

        let minSegment = max(0.0001, configuration.minSegmentDistance)

        for i in 1..<samples.count {
            let prevLoc = samples[i - 1].location
            let loc = samples[i].location

            if loc.x < minX { minX = loc.x }
            if loc.x > maxX { maxX = loc.x }
            if loc.y < minY { minY = loc.y }
            if loc.y > maxY { maxY = loc.y }

            totalPathLength += hypot(loc.x - prevLoc.x, loc.y - prevLoc.y)

            let lastAnchor = anchors[anchors.count - 1]
            if hypot(loc.x - lastAnchor.x, loc.y - lastAnchor.y) >= minSegment {
                anchors.append(loc)
            }
        }

        let span = max(maxX - minX, maxY - minY)
        guard span >= configuration.minPeakToPeakSpan else {
            return .none
        }

        let averageSpeed = totalPathLength / CGFloat(elapsed)
        guard averageSpeed >= configuration.minAverageSpeed else {
            return .none
        }

        guard anchors.count >= 3 else {
            return .none
        }

        var reversals = 0
        var sumAxisX: CGFloat = 0
        var sumAxisY: CGFloat = 0
        var reversalAnchors: [CGPoint] = []

        for k in 1..<(anchors.count - 1) {
            let v1x = anchors[k].x - anchors[k - 1].x
            let v1y = anchors[k].y - anchors[k - 1].y
            let v2x = anchors[k + 1].x - anchors[k].x
            let v2y = anchors[k + 1].y - anchors[k].y

            let mag1 = hypot(v1x, v1y)
            let mag2 = hypot(v2x, v2y)
            guard mag1 > 0, mag2 > 0 else { continue }

            let u1x = v1x / mag1
            let u1y = v1y / mag1
            let u2x = v2x / mag2
            let u2y = v2y / mag2

            let cosTheta = Double(u1x * u2x + u1y * u2y)
            if cosTheta <= configuration.reversalAngleCosThreshold {
                reversals += 1
                reversalAnchors.append(anchors[k - 1])
                reversalAnchors.append(anchors[k])
                reversalAnchors.append(anchors[k + 1])

                let rawAxisX = u1x - u2x
                let rawAxisY = u1y - u2y
                let rawAxisMag = hypot(rawAxisX, rawAxisY)
                if rawAxisMag > 0 {
                    let pairAxisX = rawAxisX / rawAxisMag
                    let pairAxisY = rawAxisY / rawAxisMag
                    if sumAxisX == 0 && sumAxisY == 0 {
                        sumAxisX = pairAxisX
                        sumAxisY = pairAxisY
                    } else {
                        let sign: CGFloat = (pairAxisX * sumAxisX + pairAxisY * sumAxisY) >= 0 ? 1.0 : -1.0
                        sumAxisX += sign * pairAxisX
                        sumAxisY += sign * pairAxisY
                    }
                }
            }
        }

        guard reversals >= configuration.minReversals else {
            return .none
        }

        let dominantAxisMag = hypot(sumAxisX, sumAxisY)
        guard dominantAxisMag > 0, !reversalAnchors.isEmpty else {
            return .none
        }
        let axisX = sumAxisX / dominantAxisMag
        let axisY = sumAxisY / dominantAxisMag

        var minProj = CGFloat.greatestFiniteMagnitude
        var maxProj = -CGFloat.greatestFiniteMagnitude
        for pt in reversalAnchors {
            let proj = pt.x * axisX + pt.y * axisY
            if proj < minProj { minProj = proj }
            if proj > maxProj { maxProj = proj }
        }
        guard (maxProj - minProj) >= configuration.minPeakToPeakSpan else {
            return .none
        }

        lastTriggerTime = sample.timestamp
        clearActiveStroke()
        return .triggered(
            at: sample.location,
            latencyFromFirstSample: elapsed,
            reversals: reversals
        )
    }

    private func clearActiveStroke() {
        samples.removeAll(keepingCapacity: true)
    }
}
