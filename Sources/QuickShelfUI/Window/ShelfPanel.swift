import AppKit

@MainActor
public final class ShelfPanel: NSPanel {
    public var onEscapePressed: (() -> Void)?
    public var onPasteRequested: (() -> Void)?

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
        // Keep false so clicking the panel makes it key for Esc/Cmd+V, while orderFrontRegardless()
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

    override public func cancelOperation(_ sender: Any?) {
        onEscapePressed?()
    }

    override public func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onEscapePressed?()
            return
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v" {
            onPasteRequested?()
            return
        }
        super.keyDown(with: event)
    }
}
