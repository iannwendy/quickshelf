import CoreGraphics
import Foundation

public struct ShakeConfiguration: Sendable, Equatable {
    public var windowDuration: TimeInterval
    public var minReversals: Int
    public var minSegmentDistance: CGFloat
    public var minPeakToPeakSpan: CGFloat
    public var reversalAngleCosThreshold: Double
    public var minAverageSpeed: CGFloat
    public var cooldownDuration: TimeInterval
    public var requireActiveDrag: Bool

    public init(
        windowDuration: TimeInterval = 0.45,
        minReversals: Int = 3,
        minSegmentDistance: CGFloat = 22.0,
        minPeakToPeakSpan: CGFloat = 36.0,
        reversalAngleCosThreshold: Double = -0.35,
        minAverageSpeed: CGFloat = 260.0,
        cooldownDuration: TimeInterval = 0.85,
        requireActiveDrag: Bool = true
    ) {
        self.windowDuration = windowDuration
        self.minReversals = minReversals
        self.minSegmentDistance = minSegmentDistance
        self.minPeakToPeakSpan = minPeakToPeakSpan
        self.reversalAngleCosThreshold = reversalAngleCosThreshold
        self.minAverageSpeed = minAverageSpeed
        self.cooldownDuration = cooldownDuration
        self.requireActiveDrag = requireActiveDrag
    }
}

public struct ShelfConfiguration: Sendable, Equatable {
    public var defaultPanelSize: CGSize
    public var cascadeOffset: CGPoint
    public var screenEdgeInset: CGFloat
    public var emptyShakeGraceDuration: TimeInterval
    public var autoRemoveOnSuccessfulDragOut: Bool
    public var deduplicatePerShelf: Bool
    public var maxSimultaneousShelves: Int
    public var isHeadlessTesting: Bool

    public init(
        defaultPanelSize: CGSize = CGSize(width: 280, height: 220),
        cascadeOffset: CGPoint = CGPoint(x: 28, y: -28),
        screenEdgeInset: CGFloat = 8.0,
        emptyShakeGraceDuration: TimeInterval = 1.5,
        autoRemoveOnSuccessfulDragOut: Bool = true,
        deduplicatePerShelf: Bool = true,
        maxSimultaneousShelves: Int = 12,
        isHeadlessTesting: Bool = false
    ) {
        self.defaultPanelSize = defaultPanelSize
        self.cascadeOffset = cascadeOffset
        self.screenEdgeInset = screenEdgeInset
        self.emptyShakeGraceDuration = emptyShakeGraceDuration
        self.autoRemoveOnSuccessfulDragOut = autoRemoveOnSuccessfulDragOut
        self.deduplicatePerShelf = deduplicatePerShelf
        self.maxSimultaneousShelves = maxSimultaneousShelves
        self.isHeadlessTesting = isHeadlessTesting
    }
}
