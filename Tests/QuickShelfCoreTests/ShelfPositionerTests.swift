import CoreGraphics
import Testing
@testable import QuickShelfCore

@Suite("ShelfPositioner Tests")
struct ShelfPositionerTests {
    private let panelSize = CGSize(width: 280, height: 220)
    private let mainVisibleFrame = CGRect(x: 0, y: 38, width: 1440, height: 862)
    private let edgeInset: CGFloat = 8.0

    private func assertWithinVisibleBounds(_ origin: CGPoint, size: CGSize? = nil, visibleFrame: CGRect, inset: CGFloat = 8.0) {
        let frame = CGRect(origin: origin, size: size ?? panelSize)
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

    @Test("P1-04: safeVisibleFrame protects MacBook Notch even inside Full-Screen Spaces")
    func safeVisibleFrameClampsNotchTop() {
        let screenFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // Full-Screen Space: visibleFrame.maxY == screenFrame.maxY
        let fullScreenVisible = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let safeNotched = ShelfPositioner.safeVisibleFrame(
            for: screenFrame,
            visibleFrame: fullScreenVisible,
            safeAreaTop: 37
        )
        #expect(safeNotched.maxY == 945)
        #expect(safeNotched.height == 945)

        // Non-notched external display (safeAreaTop == 0) remains untouched
        let nonNotchedVisible = CGRect(x: 0, y: 50, width: 2560, height: 1365)
        let safeNonNotched = ShelfPositioner.safeVisibleFrame(
            for: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleFrame: nonNotchedVisible,
            safeAreaTop: 0
        )
        #expect(safeNonNotched == nonNotchedVisible)
    }

    @Test("computeSmartSpawnOrigin offsets diagonally from cursor without covering cursor and flips near edges")
    func smartSpawnOriginOffsetsAndFlipsCleanly() {
        let compactSize = CGSize(width: 196, height: 196)
        let centerCursor = CGPoint(x: 700, y: 500)
        let origin = ShelfPositioner.computeSmartSpawnOrigin(
            nearCursor: centerCursor,
            panelSize: compactSize,
            visibleFrame: mainVisibleFrame,
            existingFrames: []
        )
        let frame = CGRect(origin: origin, size: compactSize)
        #expect(!frame.contains(centerCursor))
        #expect(origin.x == centerCursor.x + 26.0)
        #expect(frame.maxY == centerCursor.y - 26.0)
        assertWithinVisibleBounds(origin, size: compactSize, visibleFrame: mainVisibleFrame, inset: 12.0)

        // Near bottom-right corner -> flips left and above cursor
        let cornerCursor = CGPoint(x: mainVisibleFrame.maxX - 40, y: mainVisibleFrame.minY + 40)
        let flippedOrigin = ShelfPositioner.computeSmartSpawnOrigin(
            nearCursor: cornerCursor,
            panelSize: compactSize,
            visibleFrame: mainVisibleFrame,
            existingFrames: []
        )
        let flippedFrame = CGRect(origin: flippedOrigin, size: compactSize)
        #expect(!flippedFrame.contains(cornerCursor))
        #expect(flippedFrame.maxX <= cornerCursor.x - 26.0 + 0.001)
        #expect(flippedFrame.minY >= cornerCursor.y + 26.0 - 0.001)
        assertWithinVisibleBounds(flippedOrigin, size: compactSize, visibleFrame: mainVisibleFrame, inset: 12.0)
    }

    @Test("P1-09: computeExpandedFrame anchors top-center downward and clamps strictly inside safeVisibleFrame")
    func expandedFrameTopCenterAnchoredAndClamped() {
        let compact = CGRect(x: 600, y: 500, width: 196, height: 196) // top maxY = 696, midX = 698
        let expandedSize = CGSize(width: 328, height: 420)
        let expanded = ShelfPositioner.computeExpandedFrame(
            from: compact,
            targetSize: expandedSize,
            safeVisibleFrame: mainVisibleFrame,
            edgeInset: 10
        )
        #expect(abs(expanded.midX - compact.midX) < 0.001)
        #expect(abs(expanded.maxY - compact.maxY) < 0.001)
        assertWithinVisibleBounds(expanded.origin, size: expandedSize, visibleFrame: mainVisibleFrame, inset: 10)

        // Near bottom edge -> clamps up so bottom stays above Dock
        let lowCompact = CGRect(x: 600, y: 80, width: 196, height: 196) // maxY = 276, expanding 420 down would hit -144
        let clampedExpanded = ShelfPositioner.computeExpandedFrame(
            from: lowCompact,
            targetSize: expandedSize,
            safeVisibleFrame: mainVisibleFrame,
            edgeInset: 10
        )
        assertWithinVisibleBounds(clampedExpanded.origin, size: expandedSize, visibleFrame: mainVisibleFrame, inset: 10)
    }

    @Test("P1-05: isOuterScreenEdge suppresses auto-dock on interior multi-monitor bridges")
    func multiMonitorInteriorEdgeDetection() {
        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let rightMonitor = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let screens = [leftMonitor, rightMonitor]

        // Shared bridge at x = 0 (midY = 450) is NOT an outer edge on either monitor
        #expect(ShelfPositioner.isOuterScreenEdge(.right, of: leftMonitor, atY: 450, allScreenFrames: screens) == false)
        #expect(ShelfPositioner.isOuterScreenEdge(.left, of: rightMonitor, atY: 450, allScreenFrames: screens) == false)

        // Outer edges at x = -1920 and x = 1440 ARE outer edges
        #expect(ShelfPositioner.isOuterScreenEdge(.left, of: leftMonitor, atY: 450, allScreenFrames: screens) == true)
        #expect(ShelfPositioner.isOuterScreenEdge(.right, of: rightMonitor, atY: 450, allScreenFrames: screens) == true)

        // Above rightMonitor's top (y = 1000 > 900), leftMonitor's right edge has NO adjoining monitor -> outer edge!
        #expect(ShelfPositioner.isOuterScreenEdge(.right, of: leftMonitor, atY: 1000, allScreenFrames: screens) == true)
    }

    @Test("P1-03: clampFrame rescues off-screen shelf after external monitor disconnect")
    func clampFrameRecoversAfterMonitorUnplug() {
        let strandedFrame = CGRect(x: 3000, y: 500, width: 196, height: 196)
        let survivingScreens = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        let rescued = ShelfPositioner.clampFrame(strandedFrame, into: survivingScreens, edgeInset: 8)
        #expect(rescued.size == strandedFrame.size)
        assertWithinVisibleBounds(rescued.origin, size: rescued.size, visibleFrame: survivingScreens[0], inset: 8)
    }
}
