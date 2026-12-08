import AppKit
import QuickShelfCore

@MainActor
public enum ShelfAppearance {
    public static let cornerRadius: CGFloat = 14.0
    public static let rowCornerRadius: CGFloat = 9.0
    public static let contentPadding: CGFloat = 10.0
    public static let rowHeight: CGFloat = 46.0
    public static let rowSpacing: CGFloat = 6.0

    public static let borderColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.12)
    }

    public static let dropHighlightColor = NSColor.controlAccentColor

    public static let dropHighlightFillColor = NSColor.controlAccentColor.withAlphaComponent(0.12)

    public static let rowBackgroundColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.045)
    }

    public static let rowHoverBackgroundColor = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor.white.withAlphaComponent(0.13)
            : NSColor.black.withAlphaComponent(0.08)
    }

    public static let errorBannerBackgroundColor = NSColor.systemRed.withAlphaComponent(0.16)
    public static let errorBannerBorderColor = NSColor.systemRed.withAlphaComponent(0.55)

    public static let primaryTextColor = NSColor.labelColor
    public static let secondaryTextColor = NSColor.secondaryLabelColor

    public static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    public static let itemTitleFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    public static let subtitleFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    public static let badgeFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    public static let emptyTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    public static let emptySubtitleFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)

    public static func accentColor(for kind: ShelfContentKind) -> NSColor {
        switch kind {
        case .file:
            return .systemBlue
        case .text:
            return .systemOrange
        case .image:
            return .systemPurple
        case .url:
            return .systemTeal
        }
    }

    public static func symbolName(for item: ShelfItem) -> String {
        switch item.payload {
        case .file(let filePayload):
            return filePayload.isDirectory ? "folder.fill" : "doc.fill"
        case .text:
            return "doc.text.fill"
        case .image:
            return "photo.fill"
        case .url:
            return "link"
        }
    }
}
