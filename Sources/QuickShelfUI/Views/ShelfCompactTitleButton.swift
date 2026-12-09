import AppKit
import QuartzCore
import QuickShelfCore

@MainActor
public final class ShelfCompactTitleButton: NSView, NSTextFieldDelegate {
    public var titleText: String = "" {
        didSet {
            guard oldValue != titleText else { return }
            stopMarquee()
            displayLabel.stringValue = titleText
            marqueeLabel.stringValue = titleText
            updateAccessibility()
            needsLayout = true
        }
    }

    public var tooltipText: String = "" {
        didSet {
            toolTip = tooltipText.isEmpty ? titleText : tooltipText
        }
    }

    public var isExpanded: Bool = false {
        didSet {
            guard oldValue != isExpanded else { return }
            updateChevronRotation(animated: true)
            updateAccessibility()
        }
    }

    public var showsExpandChevron: Bool = true {
        didSet {
            guard oldValue != showsExpandChevron else { return }
            updateChevronVisibility()
            updateAccessibility()
        }
    }

    public var onToggleExpand: (() -> Void)?
    public var onCommitRename: ((String?) -> Void)?
    public var onContextMenuRequested: ((_ event: NSEvent) -> NSMenu?)?

    public private(set) var isRenaming: Bool = false
    public private(set) var isMarqueeActive: Bool = false

    public override var mouseDownCanMoveWindow: Bool { false }

    public override var intrinsicContentSize: NSSize {
        NSSize(width: 172, height: 26)
    }

    // MARK: - Subviews

    private let pillBackgroundView = NonHitTestingView(frame: .zero)
    private let contentGroupView = NonHitTestingView(frame: .zero)
    private let marqueeClipView = NonHitTestingView(frame: .zero)
    private let displayLabel = PassThroughTextField.makeLabel("")
    private let marqueeLabel = PassThroughTextField.makeLabel("")
    private let chevronView = PassThroughImageView(frame: .zero)
    private let renameTextField = NSTextField(frame: .zero)

    private var chevronWidthConstraint: NSLayoutConstraint!
    private var chevronLeadingConstraint: NSLayoutConstraint!

    private let fadeMaskLayer = CAGradientLayer()

    private var trackingAreaRef: NSTrackingArea?
    private var isHovered: Bool = false
    private var isPressed: Bool = false
    private var marqueeTimer: Timer?
    private var marqueeGeneration: UInt64 = 0

    private static let marqueeScrollSpeed: CGFloat = 36.0 // pt/s per Blueprint 1.4C
    private static let marqueeAnimationKey = "quickshelf.titleMarquee"

    public convenience init() {
        self.init(frame: NSRect(x: 0, y: 0, width: 172, height: 26))
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopMarquee()
        }
    }

    public override func removeFromSuperview() {
        stopMarquee()
        super.removeFromSuperview()
    }

    private func setupUI() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        setAccessibilityElement(true)
        setAccessibilityRole(.button)

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        pillBackgroundView.layer?.cornerRadius = 8.0
        pillBackgroundView.layer?.cornerCurve = .continuous

        contentGroupView.wantsLayer = true
        contentGroupView.translatesAutoresizingMaskIntoConstraints = false

        marqueeClipView.wantsLayer = true
        marqueeClipView.layer?.masksToBounds = true
        marqueeClipView.translatesAutoresizingMaskIntoConstraints = false

        // Middle truncation keeps file extensions visible on long filenames (P2-05)
        displayLabel.font = ShelfAppearance.compactTitleFont
        displayLabel.textColor = .labelColor
        displayLabel.alignment = .center
        displayLabel.lineBreakMode = .byTruncatingMiddle
        displayLabel.cell?.truncatesLastVisibleLine = true
        displayLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        displayLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        marqueeLabel.font = ShelfAppearance.compactTitleFont
        marqueeLabel.textColor = .labelColor
        marqueeLabel.alignment = .left
        marqueeLabel.lineBreakMode = .byClipping
        marqueeLabel.isHidden = true
        marqueeLabel.translatesAutoresizingMaskIntoConstraints = true

        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9.0, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(chevronConfig)
        chevronView.contentTintColor = .secondaryLabelColor
        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.wantsLayer = true
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        renameTextField.font = ShelfAppearance.compactTitleFont
        renameTextField.alignment = .center
        renameTextField.isBordered = false
        renameTextField.isBezeled = false
        renameTextField.drawsBackground = false
        renameTextField.focusRingType = .none
        renameTextField.usesSingleLineMode = true
        renameTextField.lineBreakMode = .byClipping
        renameTextField.delegate = self
        renameTextField.isHidden = true
        renameTextField.wantsLayer = true
        renameTextField.layer?.cornerRadius = 6.0
        renameTextField.layer?.cornerCurve = .continuous
        renameTextField.layer?.borderWidth = 1.25
        renameTextField.translatesAutoresizingMaskIntoConstraints = false

        marqueeClipView.addSubview(displayLabel)
        marqueeClipView.addSubview(marqueeLabel)

        contentGroupView.addSubview(marqueeClipView)
        contentGroupView.addSubview(chevronView)
        pillBackgroundView.addSubview(contentGroupView)
        addSubview(pillBackgroundView)
        addSubview(renameTextField)

        chevronWidthConstraint = chevronView.widthAnchor.constraint(equalToConstant: 12)
        chevronLeadingConstraint = chevronView.leadingAnchor.constraint(equalTo: marqueeClipView.trailingAnchor, constant: 4)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),

            pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBackgroundView.topAnchor.constraint(equalTo: topAnchor),
            pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor),

            contentGroupView.centerXAnchor.constraint(equalTo: pillBackgroundView.centerXAnchor),
            contentGroupView.leadingAnchor.constraint(greaterThanOrEqualTo: pillBackgroundView.leadingAnchor, constant: 8),
            contentGroupView.trailingAnchor.constraint(lessThanOrEqualTo: pillBackgroundView.trailingAnchor, constant: -8),
            contentGroupView.topAnchor.constraint(equalTo: pillBackgroundView.topAnchor, constant: 2),
            contentGroupView.bottomAnchor.constraint(equalTo: pillBackgroundView.bottomAnchor, constant: -2),

            marqueeClipView.leadingAnchor.constraint(equalTo: contentGroupView.leadingAnchor),
            marqueeClipView.topAnchor.constraint(equalTo: contentGroupView.topAnchor),
            marqueeClipView.bottomAnchor.constraint(equalTo: contentGroupView.bottomAnchor),

            chevronLeadingConstraint,
            chevronView.trailingAnchor.constraint(equalTo: contentGroupView.trailingAnchor),
            chevronView.centerYAnchor.constraint(equalTo: contentGroupView.centerYAnchor),
            chevronWidthConstraint,
            chevronView.heightAnchor.constraint(equalToConstant: 12),

            displayLabel.leadingAnchor.constraint(equalTo: marqueeClipView.leadingAnchor),
            displayLabel.trailingAnchor.constraint(equalTo: marqueeClipView.trailingAnchor),
            displayLabel.centerYAnchor.constraint(equalTo: marqueeClipView.centerYAnchor),

            renameTextField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            renameTextField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            renameTextField.centerYAnchor.constraint(equalTo: centerYAnchor),
            renameTextField.heightAnchor.constraint(equalToConstant: 22)
        ])

        updateChevronVisibility()

        fadeMaskLayer.startPoint = CGPoint(x: 0.0, y: 0.5)
        fadeMaskLayer.endPoint = CGPoint(x: 1.0, y: 0.5)
        fadeMaskLayer.colors = [
            NSColor.clear.cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.clear.cgColor
        ]
    }

    // MARK: - Inline Rename

    public func beginInlineRename(currentName: String) {
        stopMarquee()
        isRenaming = true
        pillBackgroundView.isHidden = true
        renameTextField.isHidden = false
        renameTextField.stringValue = currentName
        refreshAppearance()

        if let window, !ShelfMotion.isInstantHeadless {
            window.makeFirstResponder(renameTextField)
        }
        renameTextField.selectText(nil)
    }

    public func cancelInlineRename() {
        guard isRenaming else { return }
        isRenaming = false
        renameTextField.isHidden = true
        pillBackgroundView.isHidden = false
        if let window, window.firstResponder === renameTextField.currentEditor() {
            window.makeFirstResponder(nil)
        }
        refreshAppearance()
    }

    private func commitInlineRename() {
        guard isRenaming else { return }
        let raw = renameTextField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        isRenaming = false
        renameTextField.isHidden = true
        pillBackgroundView.isHidden = false
        if let window, window.firstResponder === renameTextField.currentEditor() {
            window.makeFirstResponder(nil)
        }
        refreshAppearance()
        onCommitRename?(raw.isEmpty ? nil : raw)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitInlineRename()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelInlineRename()
            return true
        }
        return false
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        guard isRenaming else { return }
        commitInlineRename()
    }

    // MARK: - Hover Marquee (Blueprint 1.4C)

    public func stopMarquee() {
        marqueeGeneration &+= 1
        marqueeTimer?.invalidate()
        marqueeTimer = nil
        isMarqueeActive = false
        marqueeLabel.layer?.removeAnimation(forKey: Self.marqueeAnimationKey)
        marqueeLabel.isHidden = true
        displayLabel.isHidden = false
        marqueeClipView.layer?.mask = nil
    }

    private func startMarqueeIfNeeded() {
        guard !isRenaming,
              !ShelfMotion.reduceMotion,
              !ShelfMotion.isInstantHeadless else {
            return
        }

        let clipWidth = marqueeClipView.bounds.width
        guard clipWidth > 16 else { return }

        let fullTextSize = (titleText as NSString).size(withAttributes: [.font: ShelfAppearance.compactTitleFont])
        let fullWidth = ceil(fullTextSize.width) + 4.0
        guard fullWidth > clipWidth + 2.0 else { return }

        stopMarquee()
        isMarqueeActive = true
        let generation = marqueeGeneration

        let labelHeight = ceil(fullTextSize.height) + 2.0
        let labelY = floor((marqueeClipView.bounds.height - labelHeight) / 2.0)

        displayLabel.isHidden = true
        marqueeLabel.stringValue = titleText
        marqueeLabel.frame = NSRect(x: 0, y: labelY, width: fullWidth, height: labelHeight)
        marqueeLabel.isHidden = false

        // 10 pt soft horizontal edge fade mask
        let fadeFraction = min(0.18, 10.0 / clipWidth)
        fadeMaskLayer.frame = marqueeClipView.bounds
        fadeMaskLayer.locations = [
            0.0,
            NSNumber(value: Double(fadeFraction)),
            NSNumber(value: Double(1.0 - fadeFraction)),
            1.0
        ]
        marqueeClipView.layer?.mask = fadeMaskLayer

        let travelDistance = fullWidth - clipWidth + 8.0
        let scrollDuration = max(0.8, TimeInterval(travelDistance / Self.marqueeScrollSpeed))

        scheduleMarqueeStep(
            delay: 0.6,
            generation: generation,
            travelDistance: travelDistance,
            scrollDuration: scrollDuration
        )
    }

    private func scheduleMarqueeStep(
        delay: TimeInterval,
        generation: UInt64,
        travelDistance: CGFloat,
        scrollDuration: TimeInterval
    ) {
        marqueeTimer?.invalidate()
        marqueeTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isMarqueeActive, self.marqueeGeneration == generation else { return }
                guard let textLayer = self.marqueeLabel.layer else { return }

                let scroll = ShelfMotion.makeBasic(
                    keyPath: "transform.translation.x",
                    duration: scrollDuration,
                    timingFunction: CAMediaTimingFunction(name: .linear)
                )
                scroll.fromValue = 0.0
                scroll.toValue = -travelDistance
                scroll.fillMode = .forwards
                scroll.isRemovedOnCompletion = false
                textLayer.add(scroll, forKey: Self.marqueeAnimationKey)

                // Pause 1.0s at the end, then reset cleanly and cycle while hovered
                self.marqueeTimer = Timer.scheduledTimer(withTimeInterval: scrollDuration + 1.0, repeats: false) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.isMarqueeActive, self.marqueeGeneration == generation else { return }
                        self.marqueeLabel.layer?.removeAnimation(forKey: Self.marqueeAnimationKey)
                        self.scheduleMarqueeStep(
                            delay: 0.6,
                            generation: generation,
                            travelDistance: travelDistance,
                            scrollDuration: scrollDuration
                        )
                    }
                }
            }
        }
    }

    // MARK: - Mouse & Tracking Events

    public override func updateTrackingAreas() {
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

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        refreshAppearance()
        startMarqueeIfNeeded()
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        refreshAppearance()
        stopMarquee()
    }

    public override func mouseDown(with event: NSEvent) {
        guard !isRenaming else {
            super.mouseDown(with: event)
            return
        }
        isPressed = true
        refreshAppearance()
    }

    public override func mouseUp(with event: NSEvent) {
        guard !isRenaming else {
            super.mouseUp(with: event)
            return
        }
        let location = convert(event.locationInWindow, from: nil)
        let shouldFire = isPressed && bounds.contains(location)
        isPressed = false
        refreshAppearance()
        if shouldFire {
            onToggleExpand?()
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenuRequested?(event)
    }

    public override func accessibilityPerformPress() -> Bool {
        guard !isRenaming else { return false }
        onToggleExpand?()
        return true
    }

    // MARK: - Layout & Appearance

    public override func layout() {
        super.layout()
        if isMarqueeActive {
            fadeMaskLayer.frame = marqueeClipView.bounds
        }
        updateChevronRotation(animated: false)
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    private func updateAccessibility() {
        if showsExpandChevron {
            let stateHint = isExpanded ? "Collapse detail view" : "Expand detail view"
            setAccessibilityLabel("\(titleText), \(stateHint)")
        } else {
            setAccessibilityLabel(titleText)
        }
        if tooltipText.isEmpty {
            toolTip = titleText
        }
    }

    private func updateChevronVisibility() {
        chevronView.isHidden = !showsExpandChevron
        chevronWidthConstraint?.constant = showsExpandChevron ? 12 : 0
        chevronLeadingConstraint?.constant = showsExpandChevron ? 4 : 0
    }

    private func refreshAppearance() {
        let appearance = effectiveAppearance
        let labelColor = ShelfColorPalette.resolve(.labelColor, in: appearance)
        let pillColor: NSColor
        if isPressed {
            pillColor = labelColor.withAlphaComponent(0.14)
        } else if isHovered {
            pillColor = labelColor.withAlphaComponent(0.08)
        } else {
            pillColor = .clear
        }
        pillBackgroundView.layer?.backgroundColor = pillColor.cgColor

        let renameBg = ShelfColorPalette.resolve(.controlBackgroundColor, in: appearance).withAlphaComponent(0.90)
        let renameBorder = ShelfColorPalette.resolve(.controlAccentColor, in: appearance).withAlphaComponent(0.75)
        renameTextField.layer?.backgroundColor = renameBg.cgColor
        renameTextField.layer?.borderColor = renameBorder.cgColor
        renameTextField.textColor = .labelColor
    }

    private func updateChevronRotation(animated: Bool) {
        guard let layer = chevronView.layer else { return }
        let chevronConfig = NSImage.SymbolConfiguration(pointSize: 9.0, weight: .semibold)

        if animated && ShelfMotion.shouldAnimate {
            chevronView.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(chevronConfig)
            let angle: CGFloat = isExpanded ? .pi : 0.0
            let cx = layer.bounds.width > 0 ? layer.bounds.midX : 6.0
            let cy = layer.bounds.height > 0 ? layer.bounds.midY : 6.0

            var transform = CATransform3DIdentity
            transform = CATransform3DTranslate(transform, cx, cy, 0)
            transform = CATransform3DRotate(transform, angle, 0, 0, 1)
            transform = CATransform3DTranslate(transform, -cx, -cy, 0)

            let anim = ShelfMotion.makeSpring(
                keyPath: "transform",
                mass: 1.0,
                stiffness: 420.0,
                damping: 26.0
            )
            anim.fromValue = NSValue(caTransform3D: layer.presentation()?.transform ?? layer.transform)
            anim.toValue = NSValue(caTransform3D: transform)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = transform
            layer.add(anim, forKey: "quickshelf.chevronRotate")
            CATransaction.commit()
        } else {
            // Direct chevron.up/chevron.down symbol swap when static/headless/Reduce Motion
            // guarantees crisp upward orientation in every offscreen bitmap & layer snapshot.
            let symbolName = isExpanded ? "chevron.up" : "chevron.down"
            chevronView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(chevronConfig)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: "quickshelf.chevronRotate")
            layer.transform = CATransform3DIdentity
            CATransaction.commit()
        }
    }
}
