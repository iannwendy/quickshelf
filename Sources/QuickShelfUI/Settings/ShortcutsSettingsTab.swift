import AppKit
import QuickShelfCore

@MainActor
public final class ShortcutsSettingsTab: NSViewController, SettingsTabRefreshable {
    private let settingsStore: ShelfSettingsStore
    private weak var hotkeyManager: GlobalHotkeyManager?
    private let isHeadless: Bool

    internal private(set) var enableCheckboxes: [HotkeyAction: NSButton] = [:]
    internal private(set) var recorderButtons: [HotkeyAction: ShortcutRecorderButton] = [:]
    internal private(set) var statusIcons: [HotkeyAction: NSImageView] = [:]
    internal private(set) var feedbackBanner: ShortcutFeedbackBannerView!
    internal private(set) var resetShortcutsButton: NSButton!

    private var inlineValidationMessage: String?

    public init(
        settingsStore: ShelfSettingsStore,
        hotkeyManager: GlobalHotkeyManager?,
        isHeadless: Bool = false
    ) {
        self.settingsStore = settingsStore
        self.hotkeyManager = hotkeyManager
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

        // Global Hotkeys Card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Global Keyboard Shortcuts"))
        let hotkeysCard = SettingsCardView(spacing: 8)

        for (index, action) in HotkeyAction.allCases.enumerated() {
            if index > 0 {
                hotkeysCard.addSeparator()
            }

            let checkbox = SettingsUI.makeCheckbox(
                title: action.displayName,
                target: self,
                action: #selector(handleEnableCheckboxToggled(_:)),
                accessibilityLabel: "Enable \(action.displayName) shortcut"
            )
            checkbox.identifier = NSUserInterfaceItemIdentifier(action.rawValue)
            enableCheckboxes[action] = checkbox

            let recorder = ShortcutRecorderButton(action: action) { [weak self] recorded in
                self?.handleShortcutRecorded(for: action, binding: recorded)
            }
            recorderButtons[action] = recorder

            let statusIcon = NSImageView()
            statusIcon.translatesAutoresizingMaskIntoConstraints = false
            statusIcon.widthAnchor.constraint(equalToConstant: 15).isActive = true
            statusIcon.heightAnchor.constraint(equalToConstant: 15).isActive = true
            statusIcons[action] = statusIcon

            let trailing = NSStackView(views: [recorder, statusIcon])
            trailing.orientation = .horizontal
            trailing.alignment = .centerY
            trailing.spacing = 8
            trailing.translatesAutoresizingMaskIntoConstraints = false

            hotkeysCard.addRow(SettingsUI.makeHorizontalRow(leading: checkbox, trailing: trailing))
        }

        stack.addArrangedSubview(hotkeysCard)
        hotkeysCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Conflict / Sequoia -9868 feedback banner
        feedbackBanner = ShortcutFeedbackBannerView()
        stack.addArrangedSubview(feedbackBanner)
        feedbackBanner.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // In-Shelf Shortcuts Reference Card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("In-Shelf Shortcuts (When Shelf Is Focused)"))
        let referenceCard = SettingsCardView(spacing: 6)

        let pairs: [(String, String, String, String)] = [
            ("⇥ Tab", "Expand / Collapse Detail", "Space", "Quick Look Preview"),
            ("⌘K", "Open Command Bar", "⇧D", "Dock / Undock Edge"),
            ("⌘P", "Pin / Unpin Shelf", "⌘C / ⌘V", "Copy / Paste Items"),
            ("⌥Click ×", "Clear (Keep Open)", "⇧Drag Out", "Keep Shelf Open")
        ]

        for (leftKey, leftDesc, rightKey, rightDesc) in pairs {
            referenceCard.addRow(makeReferenceRow(leftKey: leftKey, leftDesc: leftDesc, rightKey: rightKey, rightDesc: rightDesc))
        }

        stack.addArrangedSubview(referenceCard)
        referenceCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Footer
        let tipLabel = SettingsUI.makeHintLabel("Include ⌃ Control or ⌘ Command for macOS 15 Sequoia & Vietnamese IME safety.")
        resetShortcutsButton = NSButton(
            title: "Reset Shortcuts",
            target: self,
            action: #selector(handleResetShortcuts(_:))
        )
        resetShortcutsButton.bezelStyle = .rounded
        resetShortcutsButton.translatesAutoresizingMaskIntoConstraints = false
        resetShortcutsButton.setAccessibilityLabel("Reset Shortcuts to Defaults")

        let footerRow = SettingsUI.makeHorizontalRow(leading: tipLabel, trailing: resetShortcutsButton)
        stack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func makeReferenceRow(leftKey: String, leftDesc: String, rightKey: String, rightDesc: String) -> NSView {
        let leftCell = makeShortcutPairView(key: leftKey, desc: leftDesc)
        let rightCell = makeShortcutPairView(key: rightKey, desc: rightDesc)

        let row = NSStackView(views: [leftCell, rightCell])
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    private func makeShortcutPairView(key: String, desc: String) -> NSView {
        let keyLabel = NSTextField(labelWithString: key)
        keyLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        keyLabel.textColor = .labelColor
        keyLabel.translatesAutoresizingMaskIntoConstraints = false
        keyLabel.widthAnchor.constraint(equalToConstant: 78).isActive = true

        let descLabel = NSTextField(labelWithString: desc)
        descLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        descLabel.textColor = .secondaryLabelColor
        descLabel.lineBreakMode = .byTruncatingTail
        descLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [keyLabel, descLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    public func refreshFromStore() {
        guard isViewLoaded else { return }
        let hotkeys = settingsStore.settings.hotkeys
        let managerErrors = hotkeyManager?.lastErrors ?? [:]

        var firstWarning: String? = inlineValidationMessage
        var isWarningError = (inlineValidationMessage != nil)

        for action in HotkeyAction.allCases {
            let binding = hotkeys[action] ?? ShelfSettings.defaultHotkeys[action]!
            enableCheckboxes[action]?.state = binding.isEnabled ? .on : .off
            recorderButtons[action]?.binding = binding
            recorderButtons[action]?.isEnabled = binding.isEnabled

            let statusIcon = statusIcons[action]
            if !binding.isEnabled {
                statusIcon?.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: "Disabled")
                statusIcon?.contentTintColor = .tertiaryLabelColor
                statusIcon?.toolTip = "Shortcut disabled"
            } else if let error = managerErrors[action] {
                statusIcon?.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Shortcut Conflict")
                statusIcon?.contentTintColor = .systemOrange
                let description = formatError(error, for: action)
                statusIcon?.toolTip = description
                if firstWarning == nil {
                    firstWarning = description
                    isWarningError = true
                }
            } else if binding.isSequoiaOptionOnlyRisk {
                statusIcon?.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Sequoia Option Warning")
                statusIcon?.contentTintColor = .systemOrange
                let warning = "\(action.displayName): Option-only shortcuts are blocked on macOS 15 Sequoia (-9868) and conflict with accented typing. Add ⌃ or ⌘."
                statusIcon?.toolTip = warning
                if firstWarning == nil {
                    firstWarning = warning
                    isWarningError = true
                }
            } else {
                statusIcon?.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Active")
                statusIcon?.contentTintColor = .systemGreen
                statusIcon?.toolTip = "Active shortcut (\(binding.displayString))"
            }
        }

        if let warning = firstWarning {
            feedbackBanner.configure(message: warning, isWarning: isWarningError)
        } else {
            feedbackBanner.configure(
                message: "All global shortcuts are active and macOS 15 Sequoia safe.",
                isWarning: false
            )
        }
    }

    public func applyRecordedBinding(_ binding: HotkeyBinding, for action: HotkeyAction) {
        handleShortcutRecorded(for: action, binding: binding)
    }

    public func stopAllShortcutRecording() {
        for button in recorderButtons.values {
            button.stopRecording()
        }
    }

    private func handleShortcutRecorded(for action: HotkeyAction, binding: HotkeyBinding) {
        // Check Sequoia Option-only restriction first
        if binding.isSequoiaOptionOnlyRisk {
            inlineValidationMessage = "macOS 15 Sequoia (-9868): Option-only shortcuts are blocked. Please include ⌃ Control or ⌘ Command."
            settingsStore.update { $0.hotkeys[action] = binding }
            if let manager = hotkeyManager {
                _ = manager.apply(bindings: settingsStore.settings.hotkeys)
            }
            refreshFromStore()
            return
        }

        // Check duplicate conflict with another enabled QuickShelf action
        if let duplicateAction = HotkeyAction.allCases.first(where: { other in
            guard other != action else { return false }
            guard let otherBinding = settingsStore.settings.hotkeys[other], otherBinding.isEnabled else { return false }
            return otherBinding.keyCode == binding.keyCode && otherBinding.modifiers == binding.modifiers
        }) {
            inlineValidationMessage = "Shortcut \(binding.displayString) is already assigned to \"\(duplicateAction.displayName)\"."
            refreshFromStore()
            return
        }

        inlineValidationMessage = nil
        settingsStore.update { $0.hotkeys[action] = binding }
        if let manager = hotkeyManager {
            _ = manager.apply(bindings: settingsStore.settings.hotkeys)
        }
        refreshFromStore()
    }

    private func formatError(_ error: HotkeyRegistrationError, for action: HotkeyAction) -> String {
        switch error {
        case .sequoiaOptionOnlyBlocked(let status):
            return "\(action.displayName): Blocked by macOS 15 Sequoia (\(status)). Include ⌃ Control or ⌘ Command."
        case .conflictOrSystemReserved(let status):
            return "\(action.displayName): Shortcut conflicts with macOS or another app (code \(status)). Choose another key."
        case .handlerInstallFailed(let status):
            return "\(action.displayName): Failed to install Carbon hotkey handler (code \(status))."
        }
    }

    @objc private func handleEnableCheckboxToggled(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue,
              let action = HotkeyAction(rawValue: raw) else {
            return
        }
        let enabled = (sender.state == .on)
        inlineValidationMessage = nil
        settingsStore.update { settings in
            var current = settings.hotkeys[action] ?? ShelfSettings.defaultHotkeys[action]!
            current.isEnabled = enabled
            settings.hotkeys[action] = current
        }
        if let manager = hotkeyManager {
            _ = manager.apply(bindings: settingsStore.settings.hotkeys)
        }
        refreshFromStore()
    }

    @objc private func handleResetShortcuts(_ sender: NSButton) {
        inlineValidationMessage = nil
        settingsStore.update { settings in
            settings.hotkeys = ShelfSettings.defaultHotkeys
        }
        if let manager = hotkeyManager {
            _ = manager.apply(bindings: settingsStore.settings.hotkeys)
        }
        refreshFromStore()
    }
}

// MARK: - Shortcut Recorder Button

@MainActor
public final class ShortcutRecorderButton: NSButton {
    public let hotkeyAction: HotkeyAction
    public var binding: HotkeyBinding {
        didSet { updateTitle() }
    }
    public private(set) var isRecording = false

    private let onRecord: @MainActor (HotkeyBinding) -> Void
    nonisolated(unsafe) private var localKeyMonitor: Any?

    public init(action hotkeyAction: HotkeyAction, onRecord: @escaping @MainActor (HotkeyBinding) -> Void) {
        self.hotkeyAction = hotkeyAction
        self.binding = ShelfSettings.defaultHotkeys[hotkeyAction] ?? HotkeyBinding(keyCode: 49, modifiers: HotkeyBinding.controlKeyMask | HotkeyBinding.optionKeyMask)
        self.onRecord = onRecord
        super.init(frame: .zero)

        bezelStyle = .rounded
        controlSize = .regular
        font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 118).isActive = true
        self.target = self
        self.action = #selector(handleClicked)

        setAccessibilityLabel("Record shortcut for \(hotkeyAction.displayName)")
        toolTip = "Click and press a new key combination (e.g. ⌃⌥Space). Press Esc to cancel."
        updateTitle()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let token = localKeyMonitor {
            NSEvent.removeMonitor(token)
        }
    }

    override public func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopRecording()
        }
    }

    @objc private func handleClicked() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    public func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        updateTitle()

        guard !HeadlessRuntime.isHeadless() else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isRecording else { return event }
            return self.processKeyEvent(event)
        }
    }

    public func stopRecording() {
        isRecording = false
        if let token = localKeyMonitor {
            NSEvent.removeMonitor(token)
            localKeyMonitor = nil
        }
        updateTitle()
    }

    @discardableResult
    internal func processKeyEvent(_ event: NSEvent) -> NSEvent? {
        // Esc cancels recording without modifying shortcut
        if event.keyCode == 53 {
            stopRecording()
            return nil
        }

        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !flags.isEmpty else {
            return nil
        }

        var carbonMods: UInt32 = 0
        if flags.contains(.command) { carbonMods |= HotkeyBinding.cmdKeyMask }
        if flags.contains(.shift) { carbonMods |= HotkeyBinding.shiftKeyMask }
        if flags.contains(.option) { carbonMods |= HotkeyBinding.optionKeyMask }
        if flags.contains(.control) { carbonMods |= HotkeyBinding.controlKeyMask }

        let recorded = HotkeyBinding(
            keyCode: UInt32(event.keyCode),
            modifiers: carbonMods,
            isEnabled: true
        )
        stopRecording()
        binding = recorded
        onRecord(recorded)
        return nil
    }

    private func updateTitle() {
        if isRecording {
            title = "Type Shortcut…"
        } else {
            title = binding.displayString
        }
    }
}

// MARK: - Live Conflict / Sequoia Feedback Banner

@MainActor
internal final class ShortcutFeedbackBannerView: NSView {
    private let iconView = NSImageView()
    private let messageLabel = NSTextField(wrappingLabelWithString: "")
    private var isWarningState = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.widthAnchor.constraint(equalToConstant: 16).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 16).isActive = true

        messageLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        messageLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(messageLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),

            messageLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            messageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            messageLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            messageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])

        configure(message: "All global shortcuts are active and macOS 15 Sequoia safe.", isWarning: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(message: String, isWarning: Bool) {
        isWarningState = isWarning
        messageLabel.stringValue = message
        if isWarning {
            iconView.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Warning")
            iconView.contentTintColor = .systemOrange
            messageLabel.textColor = .labelColor
        } else {
            iconView.image = NSImage(systemSymbolName: "checkmark.shield.fill", accessibilityDescription: "Shortcuts Active")
            iconView.contentTintColor = .systemGreen
            messageLabel.textColor = .secondaryLabelColor
        }
        updateColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isWarningState {
                layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.13).cgColor
                layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.45).cgColor
            } else {
                layer?.backgroundColor = NSColor.systemGreen.withAlphaComponent(0.08).cgColor
                layer?.borderColor = NSColor.systemGreen.withAlphaComponent(0.28).cgColor
            }
        }
    }
}
