import Foundation

public enum ShelfColor: String, CaseIterable, Codable, Sendable, Equatable {
    case neutral
    case blue
    case purple
    case pink
    case red
    case orange
    case yellow
    case green

    public var displayName: String {
        switch self {
        case .neutral: return "Default"
        case .blue: return "Blue"
        case .purple: return "Purple"
        case .pink: return "Pink"
        case .red: return "Red"
        case .orange: return "Orange"
        case .yellow: return "Yellow"
        case .green: return "Green"
        }
    }
}

public enum ShelfDockEdge: String, Codable, Sendable, Equatable {
    case left
    case right
}

public enum DetailLayoutMode: String, CaseIterable, Codable, Sendable, Equatable {
    case grid
    case list
}
