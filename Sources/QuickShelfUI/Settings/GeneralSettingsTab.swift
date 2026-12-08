import AppKit
import QuickShelfCore
import ServiceManagement

@MainActor
public final class GeneralSettingsTab: NSViewController, SettingsTabRefreshable {
    private let settingsStore: ShelfSettingsStore
    private let historyStore: ShelfHistoryStore
    private let preferencesDefaults: UserDefaults
    private let isHeadless: Bool

    internal private(set) var launchAtLoginCheckbox: NSButton!
    internal private(set) var keepOpenCheckbox: NSButton!
    internal private(set) var alwaysCopyCheckbox: NSButton!
    internal private(set) var confirmTrashCheckbox: NSButton!
    internal private(set) var autoDismissCheckbox: NSButton!
    internal private(set) var timeoutSlider: NSSlider!
    internal private(set) var timeoutValueLabel: NSTextField!
    internal private(set) var recentLimitPopup: NSPopUpButton!
    internal private(set) var clearRecentButton: NSButton!
    internal private(set) var showMenuBarIconCheckbox: NSButton!
    internal private(set) var resetDefaultsButton: NSButton!

    private var headlessLaunchAtLoginState = false
    private let recentLimitOptions: [(title: String, value: Int)] = [
        ("Off", 0),
        ("5 Shelves", 5),
        ("10 Shelves", 10),
        ("20 Shelves", 20)
    ]

    public init(
        settingsStore: ShelfSettingsStore,
        historyStore: ShelfHistoryStore,
        preferencesDefaults: UserDefaults = .standard,
        isHeadless: Bool = false
    ) {
        self.settingsStore = settingsStore
        self.historyStore = historyStore
        self.preferencesDefaults = preferencesDefaults
        self.isHeadless = isHeadless
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: SettingsWindowController.windowWidth, height: 460))
        self.view = root
        buildUI(in: root)
        refreshFromStore()
    }

    private func buildUI(in root: NSView) {
        let stack = SettingsUI.makeRootStack(in: root, spacing: 11)

        // Startup
        let startupHeader = SettingsUI.makeSectionHeader("Startup")
        stack.addArrangedSubview(startupHeader)

        let startupCard = SettingsCardView(spacing: 6)
        launchAtLoginCheckbox = SettingsUI.makeCheckbox(
            title: "Launch QuickShelf at Login",
            target: self,
            action: #selector(handleLaunchAtLoginToggled(_:)),
            toolTip: "Automatically start QuickShelf in the menu bar when you sign in."
        )
        startupCard.addRow(launchAtLoginCheckbox)
        stack.addArrangedSubview(startupCard)
        startupCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Shelf Behavior
        let behaviorHeader = SettingsUI.makeSectionHeader("Shelf Behavior")
        stack.addArrangedSubview(behaviorHeader)

        let behaviorCard = SettingsCardView(spacing: 8)
        keepOpenCheckbox = SettingsUI.makeCheckbox(
            title: "Keep shelf open after dragging out all items",
            target: self,
            action: #selector(handleKeepOpenToggled(_:)),
            toolTip: "Keeps shelves open even after all items are dragged out."
        )
        behaviorCard.addRow(keepOpenCheckbox)

        let shiftTip = SettingsUI.makeHintLabel("Tip: Hold Shift while dragging out to keep a shelf open once.")
        behaviorCard.addRow(shiftTip)

        behaviorCard.addSeparator()

        alwaysCopyCheckbox = SettingsUI.makeCheckbox(
            title: "Always copy files instead of moving on drag-out",
            target: self,
            action: #selector(handleAlwaysCopyToggled(_:)),
            toolTip: "Forces Finder copy semantics instead of same-volume move."
        )
        behaviorCard.addRow(alwaysCopyCheckbox)

        confirmTrashCheckbox = SettingsUI.makeCheckbox(
            title: "Confirm before moving files to Trash",
            target: self,
            action: #selector(handleConfirmTrashToggled(_:)),
            toolTip: "Shows a confirmation dialog before QuickShelf moves files to the macOS Trash."
        )
        behaviorCard.addRow(confirmTrashCheckbox)

        behaviorCard.addSeparator()

        autoDismissCheckbox = SettingsUI.makeCheckbox(
            title: "Auto-dismiss empty shake shelf",
            target: self,
            action: #selector(handleAutoDismissToggled(_:)),
            toolTip: "Automatically closes an empty shake-summoned shelf if nothing is dropped."
        )
        behaviorCard.addRow(autoDismissCheckbox)

        let timeoutLabel = SettingsUI.makePrimaryLabel("Empty shake shelf timeout:")
        timeoutSlider = NSSlider(
            value: 3.0,
            minValue: 1.0,
            maxValue: 10.0,
            target: self,
            action: #selector(handleTimeoutChanged(_:))
        )
        timeoutSlider.numberOfTickMarks = 10
        timeoutSlider.allowsTickMarkValuesOnly = false
        timeoutSlider.isContinuous = true
        timeoutSlider.translatesAutoresizingMaskIntoConstraints = false
        timeoutSlider.widthAnchor.constraint(equalToConstant: 140).isActive = true
        timeoutSlider.setAccessibilityLabel("Empty shake shelf timeout")
        timeoutSlider.toolTip = "Seconds before an empty shake shelf dismisses automatically."

        timeoutValueLabel = NSTextField(labelWithString: "3.0 s")
        timeoutValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        timeoutValueLabel.textColor = .secondaryLabelColor
        timeoutValueLabel.alignment = .right
        timeoutValueLabel.translatesAutoresizingMaskIntoConstraints = false
        timeoutValueLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let sliderCluster = NSStackView(views: [timeoutSlider, timeoutValueLabel])
        sliderCluster.orientation = .horizontal
        sliderCluster.alignment = .centerY
        sliderCluster.spacing = 8
        sliderCluster.translatesAutoresizingMaskIntoConstraints = false

        behaviorCard.addRow(SettingsUI.makeHorizontalRow(leading: timeoutLabel, trailing: sliderCluster))
        stack.addArrangedSubview(behaviorCard)
        behaviorCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // History & Menu Bar
        let historyHeader = SettingsUI.makeSectionHeader("History & Menu Bar")
        stack.addArrangedSubview(historyHeader)

        let historyCard = SettingsCardView(spacing: 8)
        let recentLabel = SettingsUI.makePrimaryLabel("Remember Recent Shelves:")
        recentLimitPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        recentLimitPopup.translatesAutoresizingMaskIntoConstraints = false
        recentLimitPopup.setAccessibilityLabel("Remember Recent Shelves Limit")
        for option in recentLimitOptions {
            recentLimitPopup.addItem(withTitle: option.title)
        }
        recentLimitPopup.target = self
        recentLimitPopup.action = #selector(handleRecentLimitChanged(_:))

        clearRecentButton = NSButton(title: "Clear Recent", target: self, action: #selector(handleClearRecent(_:)))
        clearRecentButton.bezelStyle = .rounded
        clearRecentButton.controlSize = .small
        clearRecentButton.translatesAutoresizingMaskIntoConstraints = false
        clearRecentButton.setAccessibilityLabel("Clear Recent Shelves")
        clearRecentButton.toolTip = "Clears Recent Shelves history while preserving Pinned Shelves."

        let historyTrailing = NSStackView(views: [recentLimitPopup, clearRecentButton])
        historyTrailing.orientation = .horizontal
        historyTrailing.alignment = .centerY
        historyTrailing.spacing = 8
        historyTrailing.translatesAutoresizingMaskIntoConstraints = false

        historyCard.addRow(SettingsUI.makeHorizontalRow(leading: recentLabel, trailing: historyTrailing))
        historyCard.addSeparator()

        showMenuBarIconCheckbox = SettingsUI.makeCheckbox(
            title: "Show QuickShelf icon in Menu Bar",
            target: self,
            action: #selector(handleShowMenuBarToggled(_:)),
            toolTip: "When hidden, you can still summon QuickShelf via Shake, Notch, or Global Shortcuts."
        )
        historyCard.addRow(showMenuBarIconCheckbox)
        stack.addArrangedSubview(historyCard)
        historyCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Footer
        let footerHint = SettingsUI.makeHintLabel("100% offline. Zero network access.")
        resetDefaultsButton = NSButton(title: "Reset Defaults", target: self, action: #selector(handleResetDefaults(_:)))
        resetDefaultsButton.bezelStyle = .rounded
        resetDefaultsButton.controlSize = .regular
        resetDefaultsButton.translatesAutoresizingMaskIntoConstraints = false
        resetDefaultsButton.setAccessibilityLabel("Reset All Settings to Defaults")
        resetDefaultsButton.toolTip = "Restore all QuickShelf settings to their default values."

        let footerRow = SettingsUI.makeHorizontalRow(leading: footerHint, trailing: resetDefaultsButton)
        stack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    public func refreshFromStore() {
        guard isViewLoaded else { return }
        let s = settingsStore.settings

        if isHeadless || HeadlessRuntime.isHeadless() {
            launchAtLoginCheckbox.state = headlessLaunchAtLoginState ? .on : .off
        } else {
            launchAtLoginCheckbox.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }

        keepOpenCheckbox.state = s.keepShelfOpenAfterDrag ? .on : .off
        alwaysCopyCheckbox.state = s.alwaysCopyFiles ? .on : .off
        confirmTrashCheckbox.state = s.confirmBeforeTrash ? .on : .off
        autoDismissCheckbox.state = s.autoDismissEmptyShelf ? .on : .off

        let clampedTimeout = min(max(s.emptyShelfDismissDelay, 1.0), 10.0)
        timeoutSlider.doubleValue = clampedTimeout
        timeoutSlider.isEnabled = s.autoDismissEmptyShelf
        timeoutValueLabel.stringValue = String(format: "%.1f s", clampedTimeout)

        if let index = recentLimitOptions.firstIndex(where: { $0.value == s.recentShelvesLimit }) {
            recentLimitPopup.selectItem(at: index)
        } else {
            recentLimitPopup.selectItem(at: 2) // 10 Shelves default
        }
        clearRecentButton.isEnabled = !historyStore.recentShelves.isEmpty
        showMenuBarIconCheckbox.state = s.showMenuBarIcon ? .on : .off
    }

    // MARK: - Actions

    @objc private func handleLaunchAtLoginToggled(_ sender: NSButton) {
        let wantEnabled = (sender.state == .on)
        if isHeadless || HeadlessRuntime.isHeadless() {
            headlessLaunchAtLoginState = wantEnabled
            return
        }
        do {
            if wantEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshFromStore()
    }

    @objc private func handleKeepOpenToggled(_ sender: NSButton) {
        settingsStore.update { $0.keepShelfOpenAfterDrag = (sender.state == .on) }
    }

    @objc private func handleAlwaysCopyToggled(_ sender: NSButton) {
        settingsStore.update { $0.alwaysCopyFiles = (sender.state == .on) }
    }

    @objc private func handleConfirmTrashToggled(_ sender: NSButton) {
        settingsStore.update { $0.confirmBeforeTrash = (sender.state == .on) }
    }

    @objc private func handleAutoDismissToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        timeoutSlider.isEnabled = enabled
        settingsStore.update { $0.autoDismissEmptyShelf = enabled }
    }

    @objc private func handleTimeoutChanged(_ sender: NSSlider) {
        let snapped = (sender.doubleValue * 2.0).rounded() / 2.0
        timeoutValueLabel.stringValue = String(format: "%.1f s", snapped)
        if abs(settingsStore.settings.emptyShelfDismissDelay - snapped) >= 0.01 {
            ShelfFeedback.perform(.sliderDetent)
            settingsStore.update { $0.emptyShelfDismissDelay = snapped }
        }
    }

    @objc private func handleRecentLimitChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < recentLimitOptions.count else { return }
        let limit = recentLimitOptions[idx].value
        historyStore.maxRecentCount = limit
        settingsStore.update { $0.recentShelvesLimit = limit }
        clearRecentButton.isEnabled = !historyStore.recentShelves.isEmpty
    }

    @objc private func handleClearRecent(_ sender: NSButton) {
        historyStore.clearRecentShelves()
        clearRecentButton.isEnabled = !historyStore.recentShelves.isEmpty
    }

    @objc private func handleShowMenuBarToggled(_ sender: NSButton) {
        settingsStore.update { $0.showMenuBarIcon = (sender.state == .on) }
    }

    @objc private func handleResetDefaults(_ sender: NSButton) {
        preferencesDefaults.removeObject(forKey: AppearanceSettingsTab.reduceAnimationsDefaultsKey)
        ShelfMotion.userReduceAnimations = false
        settingsStore.resetToDefaults()
        refreshFromStore()
    }
}
