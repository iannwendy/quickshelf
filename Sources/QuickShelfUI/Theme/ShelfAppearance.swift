import AppKit
import QuickShelfCore

@MainActor
public enum ShelfAppearance {
    // MARK: - Legacy & List Row Geometry (Preserved)
    public static let cornerRadius: CGFloat = 14.0
    public static let rowCornerRadius: CGFloat = 9.0
    public static let contentPadding: CGFloat = 10.0
    public static let rowHeight: CGFloat = 46.0
    public static let rowSpacing: CGFloat = 6.0

    // MARK: - Dropover Surface Geometry Tokens
    public static let compactSize = CGSize(width: 196, height: 196)
    public static let compactCornerRadius: CGFloat = 24
    public static let detailGridWidth: CGFloat = 328
    public static let detailListWidth: CGFloat = 308
    public static let detailMaxHeight: CGFloat = 420
    public static let detailCornerRadius: CGFloat = 22
    public static let dockedTabSize = CGSize(width: 26, height: 112)
    public static let dockedHoverWidth: CGFloat = 32
    public static let dockedCornerRadius: CGFloat = 12
    public static let toastHeight: CGFloat = 36
    public static let commandBarWidth: CGFloat = 296

    // MARK: - Dynamic Semantic Colors
    public static let borderColor = NSColor(name: nil) { appearance in
        let isDark = isDarkAppearance(appearance)
        return isDark
            ? NSColor.white.withAlphaComponent(0.16)
            : NSColor.black.withAlphaComponent(0.12)
    }

    public static let dropHighlightColor = NSColor.controlAccentColor

    public static let dropHighlightFillColor = NSColor.controlAccentColor.withAlphaComponent(0.12)

    public static let rowBackgroundColor = NSColor(name: nil) { appearance in
        let isDark = isDarkAppearance(appearance)
        return isDark
            ? NSColor.white.withAlphaComponent(0.08)
            : NSColor.black.withAlphaComponent(0.045)
    }

    public static let rowHoverBackgroundColor = NSColor(name: nil) { appearance in
        let isDark = isDarkAppearance(appearance)
        return isDark
            ? NSColor.white.withAlphaComponent(0.13)
            : NSColor.black.withAlphaComponent(0.08)
    }

    public static let errorBannerBackgroundColor = NSColor.systemRed.withAlphaComponent(0.16)
    public static let errorBannerBorderColor = NSColor.systemRed.withAlphaComponent(0.55)

    public static let primaryTextColor = NSColor.labelColor
    public static let secondaryTextColor = NSColor.secondaryLabelColor

    // MARK: - Typography Tokens
    public static let titleFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    public static let itemTitleFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    public static let subtitleFont = NSFont.systemFont(ofSize: 10.5, weight: .regular)
    public static let badgeFont = NSFont.systemFont(ofSize: 10.0, weight: .semibold)
    public static let emptyTitleFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    public static let emptySubtitleFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)

    public static let compactTitleFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    public static let compactEmptyPromptFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)
    public static let compactEmptyHintFont = NSFont.systemFont(ofSize: 10.0, weight: .regular)
    public static let countBadgeFont = NSFont.monospacedDigitSystemFont(ofSize: 11.0, weight: .bold)
    public static let detailGridItemFont = NSFont.systemFont(ofSize: 11.0, weight: .regular)
    public static let detailMetadataFont = NSFont.monospacedDigitSystemFont(ofSize: 10.0, weight: .regular)
    public static let toastMessageFont = NSFont.systemFont(ofSize: 12.0, weight: .medium)
    public static let commandBarInputFont = NSFont.systemFont(ofSize: 13.0, weight: .regular)
    public static let commandBarShortcutFont = NSFont.monospacedSystemFont(ofSize: 11.0, weight: .medium)

    // MARK: - Helpers
    public static func isDarkAppearance(_ appearance: NSAppearance?) -> Bool {
        let resolved = appearance ?? NSApp.effectiveAppearance
        return resolved.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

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
            if filePayload.isPackage {
                return filePayload.url.pathExtension.lowercased() == "app" ? "app.fill" : "doc.fill"
            }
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
