import CoreGraphics
import Foundation

public enum ShelfPositioner {
    public static func computeOrigin(
        nearCursor cursor: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        existingFrames: [CGRect],
        cascadeOffset: CGPoint = CGPoint(x: 28, y: -28),
        edgeInset: CGFloat = 8.0
    ) -> CGPoint {
        let clamp = { (origin: CGPoint) -> CGPoint in
            let insetMinX = visibleFrame.minX + edgeInset
            let insetMaxX = visibleFrame.maxX - panelSize.width - edgeInset
            let clampedX: CGFloat
            if insetMinX <= insetMaxX {
                clampedX = min(max(origin.x, insetMinX), insetMaxX)
            } else if visibleFrame.width >= panelSize.width {
                clampedX = min(max(origin.x, visibleFrame.minX), visibleFrame.maxX - panelSize.width)
            } else {
                clampedX = visibleFrame.minX + (visibleFrame.width - panelSize.width) * 0.5
            }

            let insetMinY = visibleFrame.minY + edgeInset
            let insetMaxY = visibleFrame.maxY - panelSize.height - edgeInset
            let clampedY: CGFloat
            if insetMinY <= insetMaxY {
                clampedY = min(max(origin.y, insetMinY), insetMaxY)
            } else if visibleFrame.height >= panelSize.height {
                clampedY = min(max(origin.y, visibleFrame.minY), visibleFrame.maxY - panelSize.height)
            } else {
                clampedY = visibleFrame.minY + (visibleFrame.height - panelSize.height) * 0.5
            }

            return CGPoint(x: clampedX, y: clampedY)
        }

        let initialRaw = CGPoint(
            x: cursor.x - panelSize.width * 0.5,
            y: cursor.y - panelSize.height * 0.5
        )
        var raw = initialRaw
        var candidate = clamp(raw)

        func overlapsExisting(_ origin: CGPoint) -> Bool {
            existingFrames.contains { frame in
                hypot(frame.origin.x - origin.x, frame.origin.y - origin.y) < 24.0
            }
        }

        let maxAttempts = existingFrames.count + 2
        for _ in 0..<maxAttempts {
            if !overlapsExisting(candidate) {
                return candidate
            }
            raw = CGPoint(x: raw.x + cascadeOffset.x, y: raw.y + cascadeOffset.y)
            let next = clamp(raw)
            if next == candidate {
                break
            }
            candidate = next
        }

        // If forward cascade pinned against a screen corner, try stepping in reverse direction
        if overlapsExisting(candidate) {
            var reverseRaw = candidate
            for _ in 0..<maxAttempts {
                reverseRaw = CGPoint(x: reverseRaw.x - cascadeOffset.x, y: reverseRaw.y - cascadeOffset.y)
                let next = clamp(reverseRaw)
                if !overlapsExisting(next) {
                    return next
                }
                if next == candidate {
                    break
                }
                candidate = next
            }
        }

        return candidate
    }
}
