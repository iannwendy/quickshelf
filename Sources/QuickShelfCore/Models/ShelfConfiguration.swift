import CoreGraphics
import Foundation

public struct ShakeConfiguration: Codable, Sendable, Equatable {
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

public enum ShakeSensitivity: String, CaseIterable, Codable, Sendable, Equatable {
    case high   // Gentle shake (easier trigger)
    case medium // Balanced (default, matches ShakeConfiguration())
    case low    // Vigorous shake (harder trigger)

    public var displayName: String {
        switch self {
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        }
    }

    public var shakeConfiguration: ShakeConfiguration {
        switch self {
        case .high:
            return ShakeConfiguration(
                windowDuration: 0.55,
                minReversals: 3,
                minSegmentDistance: 18.0,
                minPeakToPeakSpan: 30.0,
                reversalAngleCosThreshold: -0.35,
                minAverageSpeed: 200.0,
                cooldownDuration: 0.85,
                requireActiveDrag: true
            )
        case .medium:
            return ShakeConfiguration()
        case .low:
            return ShakeConfiguration(
                windowDuration: 0.45,
                minReversals: 4,
                minSegmentDistance: 34.0,
                minPeakToPeakSpan: 48.0,
                reversalAngleCosThreshold: -0.35,
                minAverageSpeed: 440.0,
                cooldownDuration: 0.85,
                requireActiveDrag: true
            )
        }
    }
}

public struct ShelfConfiguration: Sendable, Equatable {
    public var defaultPanelSize: CGSize
    public var cascadeOffset: CGPoint
    public var screenEdgeInset: CGFloat
    public var autoDismissEmptyShelf: Bool
    public var emptyShakeGraceDuration: TimeInterval
    public var autoRemoveOnSuccessfulDragOut: Bool
    public var deduplicatePerShelf: Bool
    public var maxSimultaneousShelves: Int
    public var isHeadlessTesting: Bool
    public var keepShelfOpenAfterDrag: Bool
    public var alwaysCopyFiles: Bool
    public var defaultColor: ShelfColor

    public init(
        defaultPanelSize: CGSize = CGSize(width: 196, height: 196),
        cascadeOffset: CGPoint = CGPoint(x: 28, y: -28),
        screenEdgeInset: CGFloat = 8.0,
        autoDismissEmptyShelf: Bool = true,
        emptyShakeGraceDuration: TimeInterval = 3.0,
        autoRemoveOnSuccessfulDragOut: Bool = true,
        deduplicatePerShelf: Bool = true,
        maxSimultaneousShelves: Int = 12,
        isHeadlessTesting: Bool = false,
        keepShelfOpenAfterDrag: Bool = false,
        alwaysCopyFiles: Bool = false,
        defaultColor: ShelfColor = .neutral
    ) {
        self.defaultPanelSize = defaultPanelSize
        self.cascadeOffset = cascadeOffset
        self.screenEdgeInset = screenEdgeInset
        self.autoDismissEmptyShelf = autoDismissEmptyShelf
        self.emptyShakeGraceDuration = emptyShakeGraceDuration
        self.autoRemoveOnSuccessfulDragOut = autoRemoveOnSuccessfulDragOut
        self.deduplicatePerShelf = deduplicatePerShelf
        self.maxSimultaneousShelves = maxSimultaneousShelves
        self.isHeadlessTesting = isHeadlessTesting
        self.keepShelfOpenAfterDrag = keepShelfOpenAfterDrag
        self.alwaysCopyFiles = alwaysCopyFiles
        self.defaultColor = defaultColor
    }
}
