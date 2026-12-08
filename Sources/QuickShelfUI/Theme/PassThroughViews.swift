import AppKit
import QuickShelfCore

@MainActor
public final class NonHitTestingView: NSView {
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
public final class PassThroughImageView: NSImageView {
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
public final class PassThroughTextField: NSTextField {
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    public static func makeLabel(_ text: String = "") -> PassThroughTextField {
        let field = PassThroughTextField(frame: .zero)
        field.stringValue = text
        field.isEditable = false
        field.isSelectable = false
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.backgroundColor = .clear
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        return field
    }
}

@MainActor
public final class PassThroughStackView: NSStackView {
    public override var mouseDownCanMoveWindow: Bool { false }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
public class NonMovableControlButton: NSButton {
    public override var mouseDownCanMoveWindow: Bool { false }
}
