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
        let initialRaw = CGPoint(
            x: cursor.x - panelSize.width * 0.5,
            y: cursor.y - panelSize.height * 0.5
        )
        return resolveCascadedOrigin(
            initialRaw: initialRaw,
            panelSize: panelSize,
            visibleFrame: visibleFrame,
            existingFrames: existingFrames,
            cascadeOffset: cascadeOffset,
            edgeInset: edgeInset,
            overlapThreshold: 24.0
        )
    }

    /// Computes a Notch-safe visible frame so shelves never slide behind the hardware Notch
    /// (even in Full-Screen Spaces where `visibleFrame.maxY == screenFrame.maxY`).
    public static func safeVisibleFrame(
        for screenFrame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat
    ) -> CGRect {
        let notchLimitY = safeAreaTop > 0 ? (screenFrame.maxY - safeAreaTop) : visibleFrame.maxY
        let safeMaxY = min(visibleFrame.maxY, notchLimitY)
        let safeHeight = max(0, safeMaxY - visibleFrame.minY)
        return CGRect(
            x: visibleFrame.minX,
            y: visibleFrame.minY,
            width: visibleFrame.width,
            height: safeHeight
        )
    }

    /// Places a newly spawned shelf `diagonalOffset` points diagonally offset from the cursor
    /// so it never spawns directly underneath the cursor, flipping cleanly near screen boundaries.
    public static func computeSmartSpawnOrigin(
        nearCursor cursor: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        existingFrames: [CGRect],
        diagonalOffset: CGFloat = 26.0,
        edgeInset: CGFloat = 12.0
    ) -> CGPoint {
        let rightCandidateX = cursor.x + diagonalOffset
        let leftCandidateX = cursor.x - diagonalOffset - panelSize.width
        let chosenX: CGFloat
        if rightCandidateX + panelSize.width <= visibleFrame.maxX - edgeInset {
            chosenX = rightCandidateX
        } else if leftCandidateX >= visibleFrame.minX + edgeInset {
            chosenX = leftCandidateX
        } else {
            chosenX = rightCandidateX
        }

        let belowCandidateY = cursor.y - diagonalOffset - panelSize.height
        let aboveCandidateY = cursor.y + diagonalOffset
        let chosenY: CGFloat
        if belowCandidateY >= visibleFrame.minY + edgeInset {
            chosenY = belowCandidateY
        } else if aboveCandidateY + panelSize.height <= visibleFrame.maxY - edgeInset {
            chosenY = aboveCandidateY
        } else {
            chosenY = belowCandidateY
        }

        return resolveCascadedOrigin(
            initialRaw: CGPoint(x: chosenX, y: chosenY),
            panelSize: panelSize,
            visibleFrame: visibleFrame,
            existingFrames: existingFrames,
            cascadeOffset: CGPoint(x: 32, y: -32),
            edgeInset: edgeInset,
            overlapThreshold: 32.0
        )
    }

    /// Computes an expanded Detail View frame anchored at the top-center of `compactFrame`
    /// so expansion grows downward without shifting the top header bar, strictly clamped inside `safeVisibleFrame`.
    public static func computeExpandedFrame(
        from compactFrame: CGRect,
        targetSize: CGSize,
        safeVisibleFrame: CGRect,
        edgeInset: CGFloat = 10
    ) -> CGRect {
        let rawOrigin = CGPoint(
            x: compactFrame.midX - targetSize.width * 0.5,
            y: compactFrame.maxY - targetSize.height
        )
        let clampedOrigin = clampOrigin(
            rawOrigin,
            panelSize: targetSize,
            visibleFrame: safeVisibleFrame,
            edgeInset: edgeInset
        )
        return CGRect(origin: clampedOrigin, size: targetSize)
    }

    /// Returns `true` if `edge` of `screenFrame` at vertical position `midY` is an outer physical edge,
    /// or `false` if another display adjoins that edge at `midY` (multi-monitor interior bridge).
    public static func isOuterScreenEdge(
        _ edge: ShelfDockEdge,
        of screenFrame: CGRect,
        atY midY: CGFloat,
        allScreenFrames: [CGRect]
    ) -> Bool {
        let tolerance: CGFloat = 2.0
        for other in allScreenFrames {
            let isSameScreen = abs(other.minX - screenFrame.minX) <= 1.0
                && abs(other.maxX - screenFrame.maxX) <= 1.0
                && abs(other.minY - screenFrame.minY) <= 1.0
                && abs(other.maxY - screenFrame.maxY) <= 1.0
            if isSameScreen {
                continue
            }
            guard midY >= other.minY - tolerance && midY <= other.maxY + tolerance else {
                continue
            }
            switch edge {
            case .left:
                if abs(other.maxX - screenFrame.minX) <= tolerance {
                    return false
                }
            case .right:
                if abs(other.minX - screenFrame.maxX) <= tolerance {
                    return false
                }
            }
        }
        return true
    }

    /// Re-clamps an existing shelf frame onto the nearest available screen after a display change or unplug.
    public static func clampFrame(
        _ frame: CGRect,
        into safeVisibleFrames: [CGRect],
        edgeInset: CGFloat = 8
    ) -> CGRect {
        guard !safeVisibleFrames.isEmpty else {
            return frame
        }

        let center = CGPoint(x: frame.midX, y: frame.midY)
        let targetScreen: CGRect

        if let containing = safeVisibleFrames.first(where: { $0.contains(center) }) {
            targetScreen = containing
        } else {
            var bestIntersectScreen: CGRect?
            var bestIntersectArea: CGFloat = 0
            for screen in safeVisibleFrames {
                let intersection = screen.intersection(frame)
                if !intersection.isNull && !intersection.isEmpty {
                    let area = intersection.width * intersection.height
                    if area > bestIntersectArea {
                        bestIntersectArea = area
                        bestIntersectScreen = screen
                    }
                }
            }

            if let intersecting = bestIntersectScreen {
                targetScreen = intersecting
            } else {
                targetScreen = safeVisibleFrames.min { a, b in
                    squaredDistance(from: center, to: a) < squaredDistance(from: center, to: b)
                } ?? safeVisibleFrames[0]
            }
        }

        let clampedOrigin = clampOrigin(
            frame.origin,
            panelSize: frame.size,
            visibleFrame: targetScreen,
            edgeInset: edgeInset
        )
        return CGRect(origin: clampedOrigin, size: frame.size)
    }

    // MARK: - Private Geometry Helpers

    private static func clampOrigin(
        _ origin: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        edgeInset: CGFloat
    ) -> CGPoint {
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

    private static func resolveCascadedOrigin(
        initialRaw: CGPoint,
        panelSize: CGSize,
        visibleFrame: CGRect,
        existingFrames: [CGRect],
        cascadeOffset: CGPoint,
        edgeInset: CGFloat,
        overlapThreshold: CGFloat
    ) -> CGPoint {
        var raw = initialRaw
        var candidate = clampOrigin(raw, panelSize: panelSize, visibleFrame: visibleFrame, edgeInset: edgeInset)

        func overlapsExisting(_ origin: CGPoint) -> Bool {
            existingFrames.contains { frame in
                hypot(frame.origin.x - origin.x, frame.origin.y - origin.y) < overlapThreshold
            }
        }

        let maxAttempts = existingFrames.count + 2
        for _ in 0..<maxAttempts {
            if !overlapsExisting(candidate) {
                return candidate
            }
            raw = CGPoint(x: raw.x + cascadeOffset.x, y: raw.y + cascadeOffset.y)
            let next = clampOrigin(raw, panelSize: panelSize, visibleFrame: visibleFrame, edgeInset: edgeInset)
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
                let next = clampOrigin(reverseRaw, panelSize: panelSize, visibleFrame: visibleFrame, edgeInset: edgeInset)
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

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let clampedX = min(max(point.x, rect.minX), rect.maxX)
        let clampedY = min(max(point.y, rect.minY), rect.maxY)
        let dx = point.x - clampedX
        let dy = point.y - clampedY
        return dx * dx + dy * dy
    }
}
