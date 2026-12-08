import Foundation

public enum ModifierTrigger: String, CaseIterable, Codable, Sendable, Equatable {
    case off
    case shift
    case option
    case control
    case command

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .shift: return "Shift"
        case .option: return "Option"
        case .control: return "Control"
        case .command: return "Command"
        }
    }
}

public enum HotkeyAction: String, CaseIterable, Codable, Sendable, Hashable, CodingKeyRepresentable {
    case newEmptyShelf
    case newClipboardShelf
    case reopenLastShelf
    case toggleVisibilityAllShelves

    public var displayName: String {
        switch self {
        case .newEmptyShelf: return "New Empty Shelf"
        case .newClipboardShelf: return "New Shelf from Clipboard"
        case .reopenLastShelf: return "Reopen Last Closed Shelf"
        case .toggleVisibilityAllShelves: return "Hide / Show All Shelves"
        }
    }
}

public struct HotkeyBinding: Codable, Sendable, Equatable {
    // Carbon Events.h modifier masks (verified against Carbon SDK: cmd=256, shift=512, option=2048, control=4096)
    public static let cmdKeyMask: UInt32 = 0x0100
    public static let shiftKeyMask: UInt32 = 0x0200
    public static let optionKeyMask: UInt32 = 0x0800
    public static let controlKeyMask: UInt32 = 0x1000

    public var keyCode: UInt32       // Carbon virtual key code (e.g. 49 = Space, 9 = V, 15 = R, 4 = H)
    public var modifiers: UInt32     // Carbon modifiers (cmdKey, controlKey, optionKey, shiftKey)
    public var isEnabled: Bool

    public init(keyCode: UInt32, modifiers: UInt32, isEnabled: Bool = true) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.isEnabled = isEnabled
    }

    /// True if Option is set without Command or Control (macOS 15 Sequoia -9868 / Vietnamese diacritic conflict risk).
    public var isSequoiaOptionOnlyRisk: Bool {
        let hasOption = (modifiers & Self.optionKeyMask) != 0
        let hasSafeAnchor = (modifiers & (Self.cmdKeyMask | Self.controlKeyMask)) != 0
        return hasOption && !hasSafeAnchor
    }

    public var displayString: String {
        var result = ""
        if (modifiers & Self.controlKeyMask) != 0 { result.append("⌃") }
        if (modifiers & Self.optionKeyMask) != 0 { result.append("⌥") }
        if (modifiers & Self.shiftKeyMask) != 0 { result.append("⇧") }
        if (modifiers & Self.cmdKeyMask) != 0 { result.append("⌘") }
        result.append(Self.keyLabel(for: keyCode))
        return result
    }

    private static func keyLabel(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "⎋"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key(\(keyCode))"
        }
    }
}

public struct ShelfSettings: Codable, Sendable, Equatable {
    // General
    public var keepShelfOpenAfterDrag: Bool = false
    public var alwaysCopyFiles: Bool = false
    public var confirmBeforeTrash: Bool = true
    public var autoDismissEmptyShelf: Bool = true
    public var emptyShelfDismissDelay: TimeInterval = 3.0
    public var recentShelvesLimit: Int = 10            // 0 = Off, 5, 10, 20
    public var showMenuBarIcon: Bool = true

    // Triggers
    public var shakeEnabled: Bool = true
    public var shakeSensitivity: ShakeSensitivity = .medium
    public var modifierTrigger: ModifierTrigger = .shift
    public var notchDropEnabled: Bool = true
    public var topEdgeFallbackOnNonNotched: Bool = true
    public var menuBarDropEnabled: Bool = true

    // Ignored Apps
    public var ignoredBundleIdentifiers: [String] = ShelfSettings.defaultIgnoredBundleIdentifiers
    public var ignoreFullScreenApps: Bool = true

    // Appearance
    public var defaultShelfColor: ShelfColor = .neutral
    public var defaultDetailLayout: DetailLayoutMode = .grid
    public var closeDetailOnOutsideClick: Bool = false
    public var showItemMetadata: Bool = true
    public var snapToScreenEdge: Bool = true
    public var autoRetractDockedShelves: Bool = false
    public var hapticFeedbackEnabled: Bool = true
    public var soundEffectsEnabled: Bool = false

    // Shortcuts (macOS 15 Sequoia safe defaults: ⌃⌥Space, ⌃⌥V, ⌃⌥R, ⌃⌥H)
    public var hotkeys: [HotkeyAction: HotkeyBinding] = ShelfSettings.defaultHotkeys

    public static let defaultIgnoredBundleIdentifiers: [String] = [
        "com.figma.Desktop",
        "com.adobe.Photoshop",
        "com.adobe.illustrator",
        "org.blenderfoundation.blender",
        "com.bohemiancoding.sketch3",
        "com.apple.FinalCut"
    ]

    public static let defaultHotkeys: [HotkeyAction: HotkeyBinding] = {
        let ctrlOpt = HotkeyBinding.controlKeyMask | HotkeyBinding.optionKeyMask
        return [
            .newEmptyShelf: HotkeyBinding(keyCode: 49, modifiers: ctrlOpt, isEnabled: true),              // ⌃⌥Space
            .newClipboardShelf: HotkeyBinding(keyCode: 9, modifiers: ctrlOpt, isEnabled: true),           // ⌃⌥V
            .reopenLastShelf: HotkeyBinding(keyCode: 15, modifiers: ctrlOpt, isEnabled: true),            // ⌃⌥R
            .toggleVisibilityAllShelves: HotkeyBinding(keyCode: 4, modifiers: ctrlOpt, isEnabled: true)   // ⌃⌥H
        ]
    }()

    public init(
        keepShelfOpenAfterDrag: Bool = false,
        alwaysCopyFiles: Bool = false,
        confirmBeforeTrash: Bool = true,
        autoDismissEmptyShelf: Bool = true,
        emptyShelfDismissDelay: TimeInterval = 3.0,
        recentShelvesLimit: Int = 10,
        showMenuBarIcon: Bool = true,
        shakeEnabled: Bool = true,
        shakeSensitivity: ShakeSensitivity = .medium,
        modifierTrigger: ModifierTrigger = .shift,
        notchDropEnabled: Bool = true,
        topEdgeFallbackOnNonNotched: Bool = true,
        menuBarDropEnabled: Bool = true,
        ignoredBundleIdentifiers: [String] = ShelfSettings.defaultIgnoredBundleIdentifiers,
        ignoreFullScreenApps: Bool = true,
        defaultShelfColor: ShelfColor = .neutral,
        defaultDetailLayout: DetailLayoutMode = .grid,
        closeDetailOnOutsideClick: Bool = false,
        showItemMetadata: Bool = true,
        snapToScreenEdge: Bool = true,
        autoRetractDockedShelves: Bool = false,
        hapticFeedbackEnabled: Bool = true,
        soundEffectsEnabled: Bool = false,
        hotkeys: [HotkeyAction: HotkeyBinding] = ShelfSettings.defaultHotkeys
    ) {
        self.keepShelfOpenAfterDrag = keepShelfOpenAfterDrag
        self.alwaysCopyFiles = alwaysCopyFiles
        self.confirmBeforeTrash = confirmBeforeTrash
        self.autoDismissEmptyShelf = autoDismissEmptyShelf
        self.emptyShelfDismissDelay = emptyShelfDismissDelay
        self.recentShelvesLimit = recentShelvesLimit
        self.showMenuBarIcon = showMenuBarIcon
        self.shakeEnabled = shakeEnabled
        self.shakeSensitivity = shakeSensitivity
        self.modifierTrigger = modifierTrigger
        self.notchDropEnabled = notchDropEnabled
        self.topEdgeFallbackOnNonNotched = topEdgeFallbackOnNonNotched
        self.menuBarDropEnabled = menuBarDropEnabled
        self.ignoredBundleIdentifiers = ignoredBundleIdentifiers
        self.ignoreFullScreenApps = ignoreFullScreenApps
        self.defaultShelfColor = defaultShelfColor
        self.defaultDetailLayout = defaultDetailLayout
        self.closeDetailOnOutsideClick = closeDetailOnOutsideClick
        self.showItemMetadata = showItemMetadata
        self.snapToScreenEdge = snapToScreenEdge
        self.autoRetractDockedShelves = autoRetractDockedShelves
        self.hapticFeedbackEnabled = hapticFeedbackEnabled
        self.soundEffectsEnabled = soundEffectsEnabled
        self.hotkeys = hotkeys
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ShelfSettings()
        self.keepShelfOpenAfterDrag = try container.decodeIfPresent(Bool.self, forKey: .keepShelfOpenAfterDrag) ?? defaults.keepShelfOpenAfterDrag
        self.alwaysCopyFiles = try container.decodeIfPresent(Bool.self, forKey: .alwaysCopyFiles) ?? defaults.alwaysCopyFiles
        self.confirmBeforeTrash = try container.decodeIfPresent(Bool.self, forKey: .confirmBeforeTrash) ?? defaults.confirmBeforeTrash
        self.autoDismissEmptyShelf = try container.decodeIfPresent(Bool.self, forKey: .autoDismissEmptyShelf) ?? defaults.autoDismissEmptyShelf
        self.emptyShelfDismissDelay = try container.decodeIfPresent(TimeInterval.self, forKey: .emptyShelfDismissDelay) ?? defaults.emptyShelfDismissDelay
        self.recentShelvesLimit = try container.decodeIfPresent(Int.self, forKey: .recentShelvesLimit) ?? defaults.recentShelvesLimit
        self.showMenuBarIcon = try container.decodeIfPresent(Bool.self, forKey: .showMenuBarIcon) ?? defaults.showMenuBarIcon
        self.shakeEnabled = try container.decodeIfPresent(Bool.self, forKey: .shakeEnabled) ?? defaults.shakeEnabled
        self.shakeSensitivity = try container.decodeIfPresent(ShakeSensitivity.self, forKey: .shakeSensitivity) ?? defaults.shakeSensitivity
        self.modifierTrigger = try container.decodeIfPresent(ModifierTrigger.self, forKey: .modifierTrigger) ?? defaults.modifierTrigger
        self.notchDropEnabled = try container.decodeIfPresent(Bool.self, forKey: .notchDropEnabled) ?? defaults.notchDropEnabled
        self.topEdgeFallbackOnNonNotched = try container.decodeIfPresent(Bool.self, forKey: .topEdgeFallbackOnNonNotched) ?? defaults.topEdgeFallbackOnNonNotched
        self.menuBarDropEnabled = try container.decodeIfPresent(Bool.self, forKey: .menuBarDropEnabled) ?? defaults.menuBarDropEnabled
        self.ignoredBundleIdentifiers = try container.decodeIfPresent([String].self, forKey: .ignoredBundleIdentifiers) ?? defaults.ignoredBundleIdentifiers
        self.ignoreFullScreenApps = try container.decodeIfPresent(Bool.self, forKey: .ignoreFullScreenApps) ?? defaults.ignoreFullScreenApps
        self.defaultShelfColor = try container.decodeIfPresent(ShelfColor.self, forKey: .defaultShelfColor) ?? defaults.defaultShelfColor
        self.defaultDetailLayout = try container.decodeIfPresent(DetailLayoutMode.self, forKey: .defaultDetailLayout) ?? defaults.defaultDetailLayout
        self.closeDetailOnOutsideClick = try container.decodeIfPresent(Bool.self, forKey: .closeDetailOnOutsideClick) ?? defaults.closeDetailOnOutsideClick
        self.showItemMetadata = try container.decodeIfPresent(Bool.self, forKey: .showItemMetadata) ?? defaults.showItemMetadata
        self.snapToScreenEdge = try container.decodeIfPresent(Bool.self, forKey: .snapToScreenEdge) ?? defaults.snapToScreenEdge
        self.autoRetractDockedShelves = try container.decodeIfPresent(Bool.self, forKey: .autoRetractDockedShelves) ?? defaults.autoRetractDockedShelves
        self.hapticFeedbackEnabled = try container.decodeIfPresent(Bool.self, forKey: .hapticFeedbackEnabled) ?? defaults.hapticFeedbackEnabled
        self.soundEffectsEnabled = try container.decodeIfPresent(Bool.self, forKey: .soundEffectsEnabled) ?? defaults.soundEffectsEnabled
        self.hotkeys = try container.decodeIfPresent([HotkeyAction: HotkeyBinding].self, forKey: .hotkeys) ?? defaults.hotkeys
    }

    public func makeShakeConfiguration() -> ShakeConfiguration {
        shakeSensitivity.shakeConfiguration
    }

    public func makeShelfConfiguration(isHeadlessTesting: Bool = false) -> ShelfConfiguration {
        ShelfConfiguration(
            autoDismissEmptyShelf: autoDismissEmptyShelf,
            emptyShakeGraceDuration: max(0.0, emptyShelfDismissDelay),
            autoRemoveOnSuccessfulDragOut: !keepShelfOpenAfterDrag,
            isHeadlessTesting: isHeadlessTesting,
            keepShelfOpenAfterDrag: keepShelfOpenAfterDrag,
            alwaysCopyFiles: alwaysCopyFiles,
            defaultColor: defaultShelfColor
        )
    }
}
