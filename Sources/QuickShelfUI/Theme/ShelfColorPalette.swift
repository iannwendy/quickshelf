import AppKit
import QuickShelfCore

@MainActor
public enum ShelfColorPalette {
    private static let darkBadgeInk = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1.0)

    public static func accentColor(for color: ShelfColor) -> NSColor {
        switch color {
        case .neutral: return .controlAccentColor
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        }
    }

    public static func swatchColor(for color: ShelfColor) -> NSColor {
        switch color {
        case .neutral: return .tertiaryLabelColor
        case .blue: return .systemBlue
        case .purple: return .systemPurple
        case .pink: return .systemPink
        case .red: return .systemRed
        case .orange: return .systemOrange
        case .yellow: return .systemYellow
        case .green: return .systemGreen
        }
    }

    public static func glassTintColor(for color: ShelfColor, appearance: NSAppearance) -> NSColor? {
        guard color != .neutral else { return nil }
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        let alpha: CGFloat = isDark ? 0.24 : 0.18
        return resolve(accentColor(for: color), in: appearance).withAlphaComponent(alpha)
    }

    public static func tintWashColor(for color: ShelfColor, appearance: NSAppearance) -> NSColor {
        guard color != .neutral else { return .clear }
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        let alpha: CGFloat
        switch color {
        case .neutral:
            alpha = 0.0
        case .blue, .purple:
            alpha = isDark ? 0.19 : 0.11
        case .pink, .red:
            alpha = isDark ? 0.18 : 0.10
        case .orange, .green:
            alpha = isDark ? 0.18 : 0.11
        case .yellow:
            alpha = isDark ? 0.16 : 0.13
        }
        return resolve(accentColor(for: color), in: appearance).withAlphaComponent(alpha)
    }

    public static func rimBorderColor(for color: ShelfColor, isDropTargeted: Bool, appearance: NSAppearance) -> NSColor {
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        if isDropTargeted {
            let base = resolve(accentColor(for: color), in: appearance)
            let alpha: CGFloat = color == .neutral
                ? (isDark ? 0.78 : 0.68)
                : 0.80
            return base.withAlphaComponent(alpha)
        }
        if color == .neutral {
            return isDark
                ? NSColor.white.withAlphaComponent(0.18)
                : NSColor.black.withAlphaComponent(0.12)
        }
        let base = resolve(accentColor(for: color), in: appearance)
        return base.withAlphaComponent(isDark ? 0.45 : 0.42)
    }

    public static func grabberColor(for color: ShelfColor, appearance: NSAppearance) -> NSColor {
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        if color == .neutral {
            return resolve(.labelColor, in: appearance).withAlphaComponent(isDark ? 0.48 : 0.45)
        }
        return resolve(accentColor(for: color), in: appearance)
    }

    public static func badgeBackgroundColor(for color: ShelfColor) -> NSColor {
        if color == .neutral {
            return .systemRed
        }
        return accentColor(for: color)
    }

    public static func badgeForegroundColor(for color: ShelfColor) -> NSColor {
        switch color {
        case .yellow:
            return darkBadgeInk
        default:
            return .white
        }
    }

    public static func opaqueBackgroundColor(for color: ShelfColor, appearance: NSAppearance) -> NSColor {
        let base = resolve(.windowBackgroundColor, in: appearance)
        guard color != .neutral else { return base }
        let tint = resolve(accentColor(for: color), in: appearance)
        let isDark = ShelfAppearance.isDarkAppearance(appearance)
        let fraction: CGFloat = isDark ? 0.12 : 0.09
        return base.blended(withFraction: fraction, of: tint) ?? base
    }

    internal static func resolve(_ color: NSColor, in appearance: NSAppearance) -> NSColor {
        var resolved = color
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB) ?? color
        }
        return resolved
    }
}

// MARK: - 8-Color Interactive Swatch Bar

@MainActor
public final class ShelfColorSwatchBar: NSView {
    public var selectedColor: ShelfColor {
        didSet {
            guard oldValue != selectedColor else { return }
            updateSwatchStates()
        }
    }

    public var onSelectColor: ((ShelfColor) -> Void)?

    private var swatchButtons: [ShelfColor: SwatchDotButton] = [:]
    private let stackView = NSStackView()

    public override var mouseDownCanMoveWindow: Bool { false }

    public override var intrinsicContentSize: NSSize {
        // 8 swatches * 20pt hit frame + 7 * 4pt spacing + 16pt horizontal margin
        NSSize(width: 204, height: 28)
    }

    public init(selectedColor: ShelfColor = .neutral, onSelectColor: ((ShelfColor) -> Void)? = nil) {
        self.selectedColor = selectedColor
        self.onSelectColor = onSelectColor
        super.init(frame: NSRect(origin: .zero, size: NSSize(width: 204, height: 28)))
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        setAccessibilityLabel("Shelf Color")

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.distribution = .equalCentering
        stackView.spacing = 4
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            stackView.heightAnchor.constraint(equalToConstant: 22)
        ])

        for color in ShelfColor.allCases {
            let dot = SwatchDotButton(shelfColor: color)
            dot.onPress = { [weak self] chosen in
                guard let self else { return }
                self.selectedColor = chosen
                self.onSelectColor?(chosen)
                self.enclosingMenuItem?.menu?.cancelTracking()
            }
            swatchButtons[color] = dot
            stackView.addArrangedSubview(dot)
        }

        updateSwatchStates()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSwatchStates()
    }

    private func updateSwatchStates() {
        for (color, button) in swatchButtons {
            button.isSelectedSwatch = (color == selectedColor)
            button.refreshAppearance()
        }
    }
}

@MainActor
private final class SwatchDotButton: NSView {
    let shelfColor: ShelfColor
    var isSelectedSwatch: Bool = false
    var onPress: ((ShelfColor) -> Void)?

    private var isHovered: Bool = false
    private var trackingAreaRef: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 20, height: 20)
    }

    init(shelfColor: ShelfColor) {
        self.shelfColor = shelfColor
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 20)
        ])
        toolTip = shelfColor.displayName
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel("Color: \(shelfColor.displayName)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func refreshAppearance() {
        setAccessibilityValue(isSelectedSwatch ? 1 : 0)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        onPress?(shelfColor)
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?(shelfColor)
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let appearance = effectiveAppearance
        let isDark = ShelfAppearance.isDarkAppearance(appearance)

        let dotDiameter: CGFloat = isHovered ? 15.0 : 14.0
        let dotRect = NSRect(
            x: (bounds.width - dotDiameter) / 2.0,
            y: (bounds.height - dotDiameter) / 2.0,
            width: dotDiameter,
            height: dotDiameter
        )

        if isSelectedSwatch {
            let ringRect = bounds.insetBy(dx: 1.0, dy: 1.0)
            let ringPath = NSBezierPath(ovalIn: ringRect)
            ringPath.lineWidth = 1.75
            let ringColor = isDark
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor.labelColor.withAlphaComponent(0.75)
            ringColor.setStroke()
            ringPath.stroke()
        }

        let circlePath = NSBezierPath(ovalIn: dotRect)

        if shelfColor == .neutral {
            NSGraphicsContext.saveGraphicsState()
            circlePath.addClip()
            // Frosted split-circle representing default glass
            let lightHalf = NSRect(x: dotRect.minX, y: dotRect.minY, width: dotRect.width / 2.0, height: dotRect.height)
            let darkHalf = NSRect(x: dotRect.midX, y: dotRect.minY, width: dotRect.width / 2.0, height: dotRect.height)
            NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 0.95).setFill()
            lightHalf.fill()
            NSColor(srgbRed: 0.36, green: 0.38, blue: 0.44, alpha: 0.90).setFill()
            darkHalf.fill()
            NSGraphicsContext.restoreGraphicsState()

            let stroke = isDark ? NSColor.white.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.22)
            stroke.setStroke()
            circlePath.lineWidth = 0.85
            circlePath.stroke()
        } else {
            let fillColor = ShelfColorPalette.resolve(
                ShelfColorPalette.swatchColor(for: shelfColor),
                in: appearance
            )
            fillColor.setFill()
            circlePath.fill()

            let rim = isDark
                ? NSColor.white.withAlphaComponent(0.20)
                : NSColor.black.withAlphaComponent(0.14)
            rim.setStroke()
            circlePath.lineWidth = 0.75
            circlePath.stroke()
        }
    }
}
