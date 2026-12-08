import CoreGraphics
import Testing
@testable import QuickShelfCore

@Suite("ShelfPositioner Tests")
struct ShelfPositionerTests {
    private let panelSize = CGSize(width: 280, height: 220)
    private let mainVisibleFrame = CGRect(x: 0, y: 38, width: 1440, height: 862)
    private let edgeInset: CGFloat = 8.0

    private func assertWithinVisibleBounds(_ origin: CGPoint, visibleFrame: CGRect, inset: CGFloat = 8.0) {
        let frame = CGRect(origin: origin, size: panelSize)
        #expect(frame.minX >= visibleFrame.minX + inset - 0.001)
        #expect(frame.maxX <= visibleFrame.maxX - inset + 0.001)
        #expect(frame.minY >= visibleFrame.minY + inset - 0.001)
        #expect(frame.maxY <= visibleFrame.maxY - inset + 0.001)
    }

    @Test("Clamps origin strictly inside visibleFrame on all 4 edges and corners")
    func clampsOnAllEdgesAndCorners() {
        let cursors: [CGPoint] = [
            CGPoint(x: mainVisibleFrame.minX, y: mainVisibleFrame.midY),        // Left edge
            CGPoint(x: mainVisibleFrame.maxX, y: mainVisibleFrame.midY),        // Right edge
            CGPoint(x: mainVisibleFrame.midX, y: mainVisibleFrame.minY),        // Bottom edge
            CGPoint(x: mainVisibleFrame.midX, y: mainVisibleFrame.maxY),        // Top edge
            CGPoint(x: mainVisibleFrame.minX, y: mainVisibleFrame.maxY),        // Top-left corner
            CGPoint(x: mainVisibleFrame.maxX, y: mainVisibleFrame.maxY),        // Top-right corner
            CGPoint(x: mainVisibleFrame.minX, y: mainVisibleFrame.minY),        // Bottom-left corner
            CGPoint(x: mainVisibleFrame.maxX, y: mainVisibleFrame.minY),        // Bottom-right corner
            CGPoint(x: mainVisibleFrame.minX - 100, y: mainVisibleFrame.maxY + 100) // Out-of-bounds
        ]

        for cursor in cursors {
            let origin = ShelfPositioner.computeOrigin(
                nearCursor: cursor,
                panelSize: panelSize,
                visibleFrame: mainVisibleFrame,
                existingFrames: [],
                edgeInset: edgeInset
            )
            assertWithinVisibleBounds(origin, visibleFrame: mainVisibleFrame, inset: edgeInset)
        }
    }

    @Test("Supports multi-monitor negative coordinates cleanly")
    func clampsOnNegativeCoordinateSecondaryDisplay() {
        let secondaryFrame = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        let cursors: [CGPoint] = [
            CGPoint(x: -960, y: 420),
            CGPoint(x: -1915, y: -115),
            CGPoint(x: -5, y: 955)
        ]

        for cursor in cursors {
            let origin = ShelfPositioner.computeOrigin(
                nearCursor: cursor,
                panelSize: panelSize,
                visibleFrame: secondaryFrame,
                existingFrames: [],
                edgeInset: edgeInset
            )
            assertWithinVisibleBounds(origin, visibleFrame: secondaryFrame, inset: edgeInset)
        }
    }

    @Test("Cascades cleanly without overlapping existing shelf origins")
    func cascadesAtSameCursorCoordinate() {
        let cursor = CGPoint(x: 720, y: 450)
        var existingFrames: [CGRect] = []

        for _ in 0..<5 {
            let origin = ShelfPositioner.computeOrigin(
                nearCursor: cursor,
                panelSize: panelSize,
                visibleFrame: mainVisibleFrame,
                existingFrames: existingFrames,
                cascadeOffset: CGPoint(x: 28, y: -28),
                edgeInset: edgeInset
            )
            assertWithinVisibleBounds(origin, visibleFrame: mainVisibleFrame, inset: edgeInset)

            for prior in existingFrames {
                let distance = hypot(prior.origin.x - origin.x, prior.origin.y - origin.y)
                #expect(distance >= 24.0)
            }
            existingFrames.append(CGRect(origin: origin, size: panelSize))
        }
    }

    @Test("Reverses cascade cleanly when pinned near bottom-right corner")
    func reverseCascadeNearCorner() {
        let cornerCursor = CGPoint(x: mainVisibleFrame.maxX - 10, y: mainVisibleFrame.minY + 10)
        let firstOrigin = ShelfPositioner.computeOrigin(
            nearCursor: cornerCursor,
            panelSize: panelSize,
            visibleFrame: mainVisibleFrame,
            existingFrames: [],
            cascadeOffset: CGPoint(x: 28, y: -28),
            edgeInset: edgeInset
        )
        let secondOrigin = ShelfPositioner.computeOrigin(
            nearCursor: cornerCursor,
            panelSize: panelSize,
            visibleFrame: mainVisibleFrame,
            existingFrames: [CGRect(origin: firstOrigin, size: panelSize)],
            cascadeOffset: CGPoint(x: 28, y: -28),
            edgeInset: edgeInset
        )

        assertWithinVisibleBounds(firstOrigin, visibleFrame: mainVisibleFrame, inset: edgeInset)
        assertWithinVisibleBounds(secondOrigin, visibleFrame: mainVisibleFrame, inset: edgeInset)
        #expect(hypot(firstOrigin.x - secondOrigin.x, firstOrigin.y - secondOrigin.y) >= 24.0)
    }

    @Test("Handles tiny visible frame smaller than panelSize without crashing")
    func tinyVisibleFrameCentersPanel() {
        let tiny = CGRect(x: 100, y: 100, width: 200, height: 150)
        let origin = ShelfPositioner.computeOrigin(
            nearCursor: CGPoint(x: 150, y: 150),
            panelSize: panelSize,
            visibleFrame: tiny,
            existingFrames: [],
            edgeInset: edgeInset
        )
        #expect(origin.x == 100 + (200 - panelSize.width) * 0.5)
        #expect(origin.y == 100 + (150 - panelSize.height) * 0.5)
    }
}
