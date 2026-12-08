import AppKit
import CoreGraphics
import Foundation
import QuickShelfCore

public struct NotchScreenGeometry: Sendable, Equatable {
    public let screenFrame: CGRect
    public let visibleFrame: CGRect
    public let safeAreaTop: CGFloat
    public let hasPhysicalNotch: Bool
    public let dropZoneRect: CGRect      // Exact notch rect (or 180×28 top-center fallback if enabled)
    public let expandedDropRect: CGRect  // dropZoneRect expanded (+56w, +40h downward)

    public static let fallbackPillWidth: CGFloat = 180.0
    public static let fallbackPillHeight: CGFloat = 28.0
    public static let expandedWidthDelta: CGFloat = 56.0
    public static let expandedHeightDelta: CGFloat = 40.0

    public init(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat,
        hasPhysicalNotch: Bool,
        dropZoneRect: CGRect,
        expandedDropRect: CGRect
    ) {
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        self.safeAreaTop = safeAreaTop
        self.hasPhysicalNotch = hasPhysicalNotch
        self.dropZoneRect = dropZoneRect
        self.expandedDropRect = expandedDropRect
    }

    /// Computes exact MacBook hardware Notch drop geometry (or top-center fallback pill on
    /// non-notched displays when `allowTopEdgeFallback == true`).
    public static func compute(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        safeAreaTop: CGFloat,
        auxiliaryTopLeftArea: CGRect?,
        auxiliaryTopRightArea: CGRect?,
        allowTopEdgeFallback: Bool
    ) -> NotchScreenGeometry? {
        guard screenFrame.width > 0, screenFrame.height > 0 else {
            return nil
        }

        let hasPhysicalNotch = safeAreaTop > 0
        let dropZoneRect: CGRect

        if hasPhysicalNotch {
            let notchHeight = safeAreaTop
            let notchY = screenFrame.maxY - notchHeight

            if let leftArea = auxiliaryTopLeftArea,
               let rightArea = auxiliaryTopRightArea,
               leftArea.width > 0,
               rightArea.width > 0,
               (rightArea.minX - leftArea.maxX) > 0 {
                let notchX = leftArea.maxX
                let notchWidth = rightArea.minX - leftArea.maxX
                dropZoneRect = CGRect(
                    x: notchX,
                    y: notchY,
                    width: notchWidth,
                    height: notchHeight
                )
            } else {
                // Defensive centered fallback when safeAreaTop > 0 but auxiliary areas are unavailable.
                let fallbackWidth = min(200.0, max(80.0, screenFrame.width * 0.25))
                dropZoneRect = CGRect(
                    x: screenFrame.midX - fallbackWidth * 0.5,
                    y: notchY,
                    width: fallbackWidth,
                    height: notchHeight
                )
            }
        } else {
            guard allowTopEdgeFallback else {
                return nil
            }
            let width = min(Self.fallbackPillWidth, max(80.0, screenFrame.width - 32.0))
            let height = min(Self.fallbackPillHeight, screenFrame.height)
            dropZoneRect = CGRect(
                x: screenFrame.midX - width * 0.5,
                y: screenFrame.maxY - height,
                width: width,
                height: height
            )
        }

        let maxExpandedWidth = max(dropZoneRect.width, screenFrame.width - 16.0)
        let expandedWidth = min(maxExpandedWidth, dropZoneRect.width + Self.expandedWidthDelta)
        let expandedHeight = min(screenFrame.height, dropZoneRect.height + Self.expandedHeightDelta)
        let rawExpandedX = dropZoneRect.midX - expandedWidth * 0.5
        let minExpandedX = screenFrame.minX + 8.0
        let maxExpandedX = max(minExpandedX, screenFrame.maxX - 8.0 - expandedWidth)
        let clampedExpandedX = min(max(rawExpandedX, minExpandedX), maxExpandedX)
        let expandedY = screenFrame.maxY - expandedHeight

        let expandedDropRect = CGRect(
            x: clampedExpandedX,
            y: expandedY,
            width: expandedWidth,
            height: expandedHeight
        )

        return NotchScreenGeometry(
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            safeAreaTop: safeAreaTop,
            hasPhysicalNotch: hasPhysicalNotch,
            dropZoneRect: dropZoneRect,
            expandedDropRect: expandedDropRect
        )
    }

    @MainActor
    public static func compute(for screen: NSScreen, allowTopEdgeFallback: Bool) -> NotchScreenGeometry? {
        compute(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            safeAreaTop: screen.safeAreaInsets.top,
            auxiliaryTopLeftArea: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightArea: screen.auxiliaryTopRightArea,
            allowTopEdgeFallback: allowTopEdgeFallback
        )
    }

    /// Notch-safe visible frame ensuring shelves spawned from a Notch drop never slide under the hardware Notch.
    public var safeVisibleFrame: CGRect {
        ShelfPositioner.safeVisibleFrame(
            for: screenFrame,
            visibleFrame: visibleFrame,
            safeAreaTop: safeAreaTop
        )
    }

    /// Anchor point centered directly below the Notch lip for spawning a populated shelf.
    public func shelfAnchorPoint(verticalGap: CGFloat = 12.0) -> CGPoint {
        let safe = safeVisibleFrame
        let rawY = dropZoneRect.minY - verticalGap
        let clampedY = min(max(rawY, safe.minY + 12.0), max(safe.minY + 12.0, safe.maxY - 12.0))
        return CGPoint(x: dropZoneRect.midX, y: clampedY)
    }
}
