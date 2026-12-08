import AppKit
import QuickShelfCore

@MainActor
public final class TriggersSettingsTab: NSViewController, SettingsTabRefreshable {
    private let settingsStore: ShelfSettingsStore
    private let isHeadless: Bool

    internal private(set) var shakeEnabledCheckbox: NSButton!
    internal private(set) var sensitivityControl: NSSegmentedControl!
    internal private(set) var sensitivityHintLabel: NSTextField!
    internal private(set) var shakeTestZone: ShakeTestZoneView!
    internal private(set) var modifierPopup: NSPopUpButton!
    internal private(set) var notchDropCheckbox: NSButton!
    internal private(set) var notchStatusBadge: NotchStatusPillView!
    internal private(set) var topEdgeFallbackCheckbox: NSButton!
    internal private(set) var menuBarDropCheckbox: NSButton!
    internal private(set) var disableInFullScreenCheckbox: NSButton!

    private let sensitivityOrder: [ShakeSensitivity] = [.low, .medium, .high]
    private let modifierOrder: [ModifierTrigger] = [.shift, .option, .control, .command, .off]

    public init(settingsStore: ShelfSettingsStore, isHeadless: Bool = false) {
        self.settingsStore = settingsStore
        self.isHeadless = isHeadless
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: SettingsWindowController.windowWidth, height: 512))
        self.view = root
        buildUI(in: root)
        refreshFromStore()
    }

    private func buildUI(in root: NSView) {
        let stack = SettingsUI.makeRootStack(in: root, spacing: 11)

        // Shake Gesture Card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Shake Gesture"))
        let shakeCard = SettingsCardView(spacing: 8)

        shakeEnabledCheckbox = SettingsUI.makeCheckbox(
            title: "Shake cursor while dragging to open a shelf",
            target: self,
            action: #selector(handleShakeEnabledToggled(_:)),
            toolTip: "Quickly wiggle the pointer back and forth while dragging files or text."
        )
        shakeCard.addRow(shakeEnabledCheckbox)

        let sensitivityLabel = SettingsUI.makePrimaryLabel("Shake Sensitivity:")
        sensitivityControl = NSSegmentedControl(
            labels: sensitivityOrder.map(\.displayName),
            trackingMode: .selectOne,
            target: self,
            action: #selector(handleSensitivityChanged(_:))
        )
        sensitivityControl.segmentStyle = .rounded
        sensitivityControl.translatesAutoresizingMaskIntoConstraints = false
        sensitivityControl.setAccessibilityLabel("Shake Sensitivity")
        sensitivityControl.toolTip = "Choose Low for vigorous shakes, Medium for balanced, or High for gentle Trackpad wiggles."
        shakeCard.addRow(SettingsUI.makeHorizontalRow(leading: sensitivityLabel, trailing: sensitivityControl))

        sensitivityHintLabel = SettingsUI.makeHintLabel("Balanced shake speed and turning span.")
        shakeCard.addRow(sensitivityHintLabel)

        shakeTestZone = ShakeTestZoneView(isHeadless: isHeadless)
        shakeCard.addRow(shakeTestZone)
        stack.addArrangedSubview(shakeCard)
        shakeCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Modifier Key Card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Drag Modifier Trigger"))
        let modifierCard = SettingsCardView(spacing: 6)

        let modifierLabel = SettingsUI.makePrimaryLabel("Hold modifier key while dragging:")
        modifierPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        modifierPopup.translatesAutoresizingMaskIntoConstraints = false
        modifierPopup.setAccessibilityLabel("Drag Modifier Trigger")
        modifierPopup.toolTip = "Hold this modifier key while dragging any file to summon a shelf immediately."
        for option in modifierOrder {
            modifierPopup.addItem(withTitle: modifierDisplayTitle(for: option))
        }
        modifierPopup.target = self
        modifierPopup.action = #selector(handleModifierChanged(_:))

        modifierCard.addRow(SettingsUI.makeHorizontalRow(leading: modifierLabel, trailing: modifierPopup))
        modifierCard.addRow(SettingsUI.makeHintLabel("Recommended for MacBook Trackpad & Three-Finger Drag users."))
        stack.addArrangedSubview(modifierCard)
        modifierCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Screen & Menu Bar Targets Card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Screen & Menu Bar Targets"))
        let targetsCard = SettingsCardView(spacing: 8)

        notchDropCheckbox = SettingsUI.makeCheckbox(
            title: "Drop onto MacBook Notch / Top Edge",
            target: self,
            action: #selector(handleNotchDropToggled(_:)),
            toolTip: "Drag items to the top-center Notch area to spawn a shelf directly below it."
        )
        let notchState = Self.hardwareNotchStatus()
        notchStatusBadge = NotchStatusPillView(text: notchState.text, hasHardwareNotch: notchState.hasNotch)
        targetsCard.addRow(SettingsUI.makeHorizontalRow(leading: notchDropCheckbox, trailing: notchStatusBadge))

        topEdgeFallbackCheckbox = SettingsUI.makeCheckbox(
            title: "Use top-center edge drop zone on non-notched displays",
            target: self,
            action: #selector(handleTopEdgeFallbackToggled(_:)),
            toolTip: "Enables a 180×28 pt top-center drop target on external monitors and non-notched Macs."
        )
        targetsCard.addRow(topEdgeFallbackCheckbox)

        targetsCard.addSeparator()

        menuBarDropCheckbox = SettingsUI.makeCheckbox(
            title: "Drop files & content onto Menu Bar icon",
            target: self,
            action: #selector(handleMenuBarDropToggled(_:)),
            toolTip: "Drop files, URLs, images, or text directly onto QuickShelf's Menu Bar icon."
        )
        targetsCard.addRow(menuBarDropCheckbox)

        targetsCard.addSeparator()

        disableInFullScreenCheckbox = SettingsUI.makeCheckbox(
            title: "Disable triggers during Full-Screen apps & games",
            target: self,
            action: #selector(handleFullScreenToggled(_:)),
            toolTip: "Prevents accidental shelves while dragging in full-screen games or video editors."
        )
        targetsCard.addRow(disableInFullScreenCheckbox)

        stack.addArrangedSubview(targetsCard)
        targetsCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    public func refreshFromStore() {
        guard isViewLoaded else { return }
        let s = settingsStore.settings

        shakeEnabledCheckbox.state = s.shakeEnabled ? .on : .off
        if let idx = sensitivityOrder.firstIndex(of: s.shakeSensitivity) {
            sensitivityControl.selectedSegment = idx
        }
        sensitivityControl.isEnabled = s.shakeEnabled
        sensitivityHintLabel.stringValue = sensitivityDescription(for: s.shakeSensitivity)
        shakeTestZone.updateSensitivity(s.shakeSensitivity)

        if let modIdx = modifierOrder.firstIndex(of: s.modifierTrigger) {
            modifierPopup.selectItem(at: modIdx)
        }

        notchDropCheckbox.state = s.notchDropEnabled ? .on : .off
        let notchState = Self.hardwareNotchStatus()
        notchStatusBadge.configure(text: notchState.text, hasHardwareNotch: notchState.hasNotch)
        topEdgeFallbackCheckbox.state = s.topEdgeFallbackOnNonNotched ? .on : .off
        topEdgeFallbackCheckbox.isEnabled = s.notchDropEnabled

        menuBarDropCheckbox.state = s.menuBarDropEnabled ? .on : .off
        disableInFullScreenCheckbox.state = s.ignoreFullScreenApps ? .on : .off
    }

    private func modifierDisplayTitle(for trigger: ModifierTrigger) -> String {
        switch trigger {
        case .shift: return "Shift (⇧)"
        case .option: return "Option (⌥)"
        case .control: return "Control (⌃)"
        case .command: return "Command (⌘)"
        case .off: return "None (Off)"
        }
    }

    private func sensitivityDescription(for sensitivity: ShakeSensitivity) -> String {
        switch sensitivity {
        case .low: return "Low: requires a vigorous, fast shake (fewest false triggers)."
        case .medium: return "Medium: balanced responsiveness for Mouse and Trackpad."
        case .high: return "High: gentle short wiggle triggers effortlessly on Trackpad."
        }
    }

    private static func hardwareNotchStatus() -> (text: String, hasNotch: Bool) {
        let hasPhysicalNotch = NSScreen.screens.contains { $0.safeAreaInsets.top > 0 }
        return hasPhysicalNotch ? ("Notch Detected", true) : ("Top-Edge Mode", false)
    }

    // MARK: - Actions

    @objc private func handleShakeEnabledToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        sensitivityControl.isEnabled = enabled
        settingsStore.update { $0.shakeEnabled = enabled }
    }

    @objc private func handleSensitivityChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0 && idx < sensitivityOrder.count else { return }
        let selected = sensitivityOrder[idx]
        sensitivityHintLabel.stringValue = sensitivityDescription(for: selected)
        shakeTestZone.updateSensitivity(selected)
        ShelfFeedback.perform(.sliderDetent)
        settingsStore.update { $0.shakeSensitivity = selected }
    }

    @objc private func handleModifierChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < modifierOrder.count else { return }
        let chosen = modifierOrder[idx]
        settingsStore.update { $0.modifierTrigger = chosen }
    }

    @objc private func handleNotchDropToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        topEdgeFallbackCheckbox.isEnabled = enabled
        settingsStore.update { $0.notchDropEnabled = enabled }
    }

    @objc private func handleTopEdgeFallbackToggled(_ sender: NSButton) {
        settingsStore.update { $0.topEdgeFallbackOnNonNotched = (sender.state == .on) }
    }

    @objc private func handleMenuBarDropToggled(_ sender: NSButton) {
        settingsStore.update { $0.menuBarDropEnabled = (sender.state == .on) }
    }

    @objc private func handleFullScreenToggled(_ sender: NSButton) {
        settingsStore.update { $0.ignoreFullScreenApps = (sender.state == .on) }
    }
}

// MARK: - Interactive Inline Shake Test Zone

@MainActor
internal final class ShakeTestZoneView: NSView {
    private let isHeadless: Bool
    private let detector: ShakeDetector
    private let borderLayer = CAShapeLayer()
    private let iconView = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "Drag & shake pointer here to test sensitivity")
    nonisolated(unsafe) private var resetTimer: Timer?
    private var isTriggered = false

    init(isHeadless: Bool) {
        self.isHeadless = isHeadless
        var cfg = ShakeSensitivity.medium.shakeConfiguration
        cfg.requireActiveDrag = false
        self.detector = ShakeDetector(configuration: cfg)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous

        heightAnchor.constraint(equalToConstant: 56).isActive = true

        borderLayer.fillColor = NSColor.clear.cgColor
        borderLayer.lineWidth = 1.25
        borderLayer.lineDashPattern = [5, 4]
        layer?.addSublayer(borderLayer)

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "Shake Test Zone")
        iconView.contentTintColor = .secondaryLabelColor

        statusLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let centerStack = NSStackView(views: [iconView, statusLabel])
        centerStack.orientation = .horizontal
        centerStack.alignment = .centerY
        centerStack.spacing = 8
        centerStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(centerStack)

        NSLayoutConstraint.activate([
            centerStack.centerXAnchor.constraint(equalTo: centerXAnchor),
            centerStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            centerStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Interactive Shake Sensitivity Test Zone")
        toolTip = "Click and shake your mouse or trackpad inside this box to preview the selected sensitivity."

        updateAppearanceColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        resetTimer?.invalidate()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            resetTimer?.invalidate()
            resetTimer = nil
        }
    }

    func updateSensitivity(_ sensitivity: ShakeSensitivity) {
        var cfg = sensitivity.shakeConfiguration
        cfg.requireActiveDrag = false
        detector.configuration = cfg
        detector.reset()
    }

    override func layout() {
        super.layout()
        borderLayer.frame = bounds
        let insetRect = bounds.insetBy(dx: 1, dy: 1)
        borderLayer.path = CGPath(roundedRect: insetRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func mouseDown(with event: NSEvent) {
        detector.reset()
        feedEvent(event, isDown: true)
    }

    override func mouseDragged(with event: NSEvent) {
        feedEvent(event, isDown: true)
    }

    override func mouseUp(with event: NSEvent) {
        detector.reset()
    }

    private func feedEvent(_ event: NSEvent, isDown: Bool) {
        let sample = ShakeSample(
            location: convert(event.locationInWindow, from: nil),
            timestamp: ProcessInfo.processInfo.systemUptime,
            isLeftButtonDown: isDown,
            isDragActive: isDown
        )
        if case .triggered = detector.process(sample) {
            flashDetected()
        }
    }

    private func flashDetected() {
        isTriggered = true
        iconView.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Shake Detected")
        iconView.contentTintColor = .systemGreen
        statusLabel.stringValue = "Shake detected!"
        statusLabel.textColor = .systemGreen
        ShelfFeedback.perform(.shelfSummoned)
        updateAppearanceColors()

        resetTimer?.invalidate()
        guard !isHeadless else { return }
        resetTimer = Timer.scheduledTimer(withTimeInterval: 1.4, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.resetVisuals()
            }
        }
    }

    private func resetVisuals() {
        isTriggered = false
        iconView.image = NSImage(systemSymbolName: "hand.draw", accessibilityDescription: "Shake Test Zone")
        iconView.contentTintColor = .secondaryLabelColor
        statusLabel.stringValue = "Drag & shake pointer here to test sensitivity"
        statusLabel.textColor = .secondaryLabelColor
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isTriggered {
                layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.10).cgColor
                borderLayer.strokeColor = NSColor.systemGreen.withAlphaComponent(0.70).cgColor
            } else {
                layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.45).cgColor
                borderLayer.strokeColor = NSColor.tertiaryLabelColor.withAlphaComponent(0.55).cgColor
            }
        }
    }
}

// MARK: - Notch Hardware Status Pill Badge

@MainActor
internal final class NotchStatusPillView: NSView {
    private let dotView = NSView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var hasHardwareNotch: Bool

    init(text: String, hasHardwareNotch: Bool) {
        self.hasHardwareNotch = hasHardwareNotch
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.75

        dotView.translatesAutoresizingMaskIntoConstraints = false
        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3

        titleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 5),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        configure(text: text, hasHardwareNotch: hasHardwareNotch)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(text: String, hasHardwareNotch: Bool) {
        self.hasHardwareNotch = hasHardwareNotch
        titleLabel.stringValue = text
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(text)
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let accent: NSColor = hasHardwareNotch ? .systemGreen : .systemBlue
            dotView.layer?.backgroundColor = accent.cgColor
            titleLabel.textColor = isDark
                ? (accent.blended(withFraction: 0.35, of: .white) ?? accent)
                : (accent.blended(withFraction: 0.25, of: .black) ?? accent)
            layer?.backgroundColor = accent.withAlphaComponent(isDark ? 0.16 : 0.11).cgColor
            layer?.borderColor = accent.withAlphaComponent(isDark ? 0.36 : 0.28).cgColor
        }
    }
}
