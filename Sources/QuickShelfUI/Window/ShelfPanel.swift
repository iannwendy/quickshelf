import AppKit
import QuickLookUI
import QuickShelfCore

@MainActor
public final class ShelfPanel: NSPanel {
    public var onEscapePressed: (() -> Void)?
    public var onPasteRequested: (() -> Void)?

    // Responder-chain callbacks (P0-11: replaces per-window global localKeyMonitorToken)
    public var onToggleDetailRequested: (() -> Void)?
    public var onQuickLookRequested: (() -> Void)?
    public var onCommandBarRequested: (() -> Void)?
    public var onToggleDockRequested: (() -> Void)?
    public var onDockToEdgeRequested: ((ShelfDockEdge) -> Void)?
    public var onTogglePinRequested: (() -> Void)?
    public var onCopyRequested: (() -> Void)?
    public var onSelectAllRequested: (() -> Void)?
    public var onRenameRequested: (() -> Void)?
    public var onOpenSelectedRequested: (() -> Void)?
    public var onFindRequested: (() -> Void)?
    public var onNewShelfRequested: (() -> Void)?
    public var onRemoveSelectedRequested: (() -> Void)?
    public var onMoveToTrashRequested: (() -> Void)?
    public var onCloseRequested: (() -> Void)?
    public var onArrowNavigationRequested: ((_ keyCode: UInt16, _ shiftHeld: Bool) -> Bool)?
    public var onFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?
    public var onKeyWindowStateChanged: ((Bool) -> Void)?

    /// Return `true` when Escape should dismiss a child overlay (e.g. Command Bar or expanded Detail View)
    /// instead of closing the entire shelf.
    public var onEscapeShouldCloseChildFirst: (() -> Bool)?

    public var quickLookCoordinator: QuickLookCoordinator?

    private var isEditingText: Bool {
        firstResponder is NSTextView || firstResponder is NSText
    }

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        // Float cleanly above Open/Save panels (.modalPanel = 8) while staying below menus (.popUpMenu = 101).
        level = NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)
        hidesOnDeactivate = false
        // Keep false so clicking the panel makes it key for keyboard shortcuts, while orderFrontRegardless()
        // still avoids stealing focus when spawning.
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none

        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
    }

    override public var canBecomeKey: Bool {
        true
    }

    override public var canBecomeMain: Bool {
        false
    }

    override public func becomeKey() {
        super.becomeKey()
        onKeyWindowStateChanged?(true)
    }

    override public func resignKey() {
        super.resignKey()
        onKeyWindowStateChanged?(false)
    }

    override public func flagsChanged(with event: NSEvent) {
        onFlagsChanged?(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        super.flagsChanged(with: event)
    }

    // MARK: - Unified Responder Chain (P0-11)

    override public func cancelOperation(_ sender: Any?) {
        // 1. Inline rename or search field editor active -> end editing ONLY, never close shelf
        if isEditingText {
            endEditing(for: nil)
            makeFirstResponder(nil)
            return
        }

        // 2. Quick Look open for this shelf -> close Quick Look ONLY
        if let ql = quickLookCoordinator, ql.isPreviewActive {
            ql.closePreview()
            return
        }

        // 3. Child overlay (Command Bar / Detail View collapse) takes priority over closing shelf
        if onEscapeShouldCloseChildFirst?() == true {
            return
        }

        // 4. Otherwise dismiss shelf
        onEscapePressed?()
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            return super.performKeyEquivalent(with: event)
        }

        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // P0-11: When a text field editor (inline rename / search) is focused, NEVER steal shelf shortcuts;
        // also route standard Edit commands so LSUIElement text fields work even without an active menu bar.
        if isEditingText {
            if event.keyCode == 53 {
                cancelOperation(nil)
                return true
            }
            if mods == .command {
                switch key {
                case "c":
                    return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
                case "v":
                    return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
                case "x":
                    return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
                case "a":
                    return NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: self)
                case "z":
                    return NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
                default:
                    return super.performKeyEquivalent(with: event)
                }
            }
            if mods == [.command, .shift], key == "z" {
                return NSApp.sendAction(Selector(("redo:")), to: nil, from: self)
            }
            return super.performKeyEquivalent(with: event)
        }

        if handleShortcutEvent(event, modifiers: mods, key: key) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override public func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""

        // P0-11: Protect active NSTextView field editors from Space/Tab/Delete/Return/Cmd+V hijack
        if isEditingText {
            if event.keyCode == 53 {
                cancelOperation(nil)
                return
            }
            super.keyDown(with: event)
            return
        }

        if event.keyCode == 53 {
            cancelOperation(nil)
            return
        }

        if handleShortcutEvent(event, modifiers: mods, key: key) {
            return
        }

        // Unmodified navigation & action keys
        let relevantMods = mods.subtracting([.numericPad, .function])
        if relevantMods.isEmpty {
            switch event.keyCode {
            case 48: // Tab
                onToggleDetailRequested?()
                return
            case 49: // Space
                onQuickLookRequested?()
                return
            case 36, 76: // Return / Enter
                onRenameRequested?()
                return
            case 51, 117: // Delete / Forward Delete
                onRemoveSelectedRequested?()
                return
            case 123, 124, 125, 126: // Arrow keys
                if onArrowNavigationRequested?(event.keyCode, false) == true {
                    return
                }
            default:
                break
            }
        } else if relevantMods == .shift {
            switch event.keyCode {
            case 36, 76: // Shift+Return -> Command Bar
                onCommandBarRequested?()
                return
            case 123: // Shift+Left -> Extend Detail selection first; dock left when unhandled (compact)
                if onArrowNavigationRequested?(event.keyCode, true) == true {
                    return
                }
                if let onDockToEdgeRequested {
                    onDockToEdgeRequested(.left)
                    return
                }
            case 124: // Shift+Right -> Extend Detail selection first; dock right when unhandled (compact)
                if onArrowNavigationRequested?(event.keyCode, true) == true {
                    return
                }
                if let onDockToEdgeRequested {
                    onDockToEdgeRequested(.right)
                    return
                }
            case 125, 126: // Shift+Up/Down -> Extend selection
                if onArrowNavigationRequested?(event.keyCode, true) == true {
                    return
                }
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    private func handleShortcutEvent(
        _ event: NSEvent,
        modifiers mods: NSEvent.ModifierFlags,
        key: String
    ) -> Bool {
        let cleanedMods = mods.subtracting([.numericPad, .function])

        if cleanedMods == .command {
            switch event.keyCode {
            case 51, 117: // ⌘⌫ Move to Trash
                onMoveToTrashRequested?()
                return true
            default:
                break
            }

            switch key {
            case "v":
                onPasteRequested?()
                return true
            case "c":
                onCopyRequested?()
                return true
            case "a":
                onSelectAllRequested?()
                return true
            case "k":
                onCommandBarRequested?()
                return true
            case "p":
                onTogglePinRequested?()
                return true
            case "r":
                onRenameRequested?()
                return true
            case "o":
                onOpenSelectedRequested?()
                return true
            case "f":
                onFindRequested?()
                return true
            case "n":
                onNewShelfRequested?()
                return true
            case "w":
                onCloseRequested?()
                return true
            default:
                return false
            }
        }

        if cleanedMods == .shift {
            if key == "d" {
                onToggleDockRequested?()
                return true
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                onCommandBarRequested?()
                return true
            }
            if event.keyCode == 123 {
                if onArrowNavigationRequested?(event.keyCode, true) == true {
                    return true
                }
                if let onDockToEdgeRequested {
                    onDockToEdgeRequested(.left)
                    return true
                }
            }
            if event.keyCode == 124 {
                if onArrowNavigationRequested?(event.keyCode, true) == true {
                    return true
                }
                if let onDockToEdgeRequested {
                    onDockToEdgeRequested(.right)
                    return true
                }
            }
        }

        return false
    }

    // MARK: - QLPreviewPanel Responder Chain (P0-10)

    nonisolated override public func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated {
            quickLookCoordinator?.acceptsPreviewPanelControl(panel) ?? false
        }
    }

    nonisolated override public func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            quickLookCoordinator?.beginPreviewPanelControl(panel)
        }
    }

    nonisolated override public func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            quickLookCoordinator?.endPreviewPanelControl(panel)
        }
    }

    public func clearAllCallbacks() {
        onEscapePressed = nil
        onPasteRequested = nil
        onToggleDetailRequested = nil
        onQuickLookRequested = nil
        onCommandBarRequested = nil
        onToggleDockRequested = nil
        onDockToEdgeRequested = nil
        onTogglePinRequested = nil
        onCopyRequested = nil
        onSelectAllRequested = nil
        onRenameRequested = nil
        onOpenSelectedRequested = nil
        onFindRequested = nil
        onNewShelfRequested = nil
        onRemoveSelectedRequested = nil
        onMoveToTrashRequested = nil
        onCloseRequested = nil
        onArrowNavigationRequested = nil
        onFlagsChanged = nil
        onKeyWindowStateChanged = nil
        onEscapeShouldCloseChildFirst = nil
        quickLookCoordinator = nil
    }
}
