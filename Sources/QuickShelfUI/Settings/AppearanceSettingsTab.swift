import AppKit
import QuickShelfCore

@MainActor
public final class AppearanceSettingsTab: NSViewController, SettingsTabRefreshable {
    public static let reduceAnimationsDefaultsKey = "com.quickshelf.reduceAnimationsOverride"

    private let settingsStore: ShelfSettingsStore
    private let preferencesDefaults: UserDefaults
    private let isHeadless: Bool

    internal private(set) var colorSwatchBar: ShelfColorSwatchBar!
    internal private(set) var selectedColorLabel: NSTextField!
    internal private(set) var detailLayoutControl: NSSegmentedControl!
    internal private(set) var closeDetailOutsideCheckbox: NSButton!
    internal private(set) var showMetadataCheckbox: NSButton!
    internal private(set) var snapToEdgeCheckbox: NSButton!
    internal private(set) var autoRetractCheckbox: NSButton!
    internal private(set) var hapticFeedbackCheckbox: NSButton!
    internal private(set) var soundEffectsCheckbox: NSButton!
    internal private(set) var reduceAnimationsCheckbox: NSButton!

    private let layoutOrder: [DetailLayoutMode] = [.grid, .list]

    public init(
        settingsStore: ShelfSettingsStore,
        preferencesDefaults: UserDefaults = .standard,
        isHeadless: Bool = false
    ) {
        self.settingsStore = settingsStore
        self.preferencesDefaults = preferencesDefaults
        self.isHeadless = isHeadless
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: SettingsWindowController.windowWidth, height: 476))
        self.view = root
        buildUI(in: root)
        refreshFromStore()
    }

    private func buildUI(in root: NSView) {
        let stack = SettingsUI.makeRootStack(in: root, spacing: 11)

        // Shelf Style & Detail View
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Shelf Style & Detail View"))
        let styleCard = SettingsCardView(spacing: 8)

        let colorLabel = SettingsUI.makePrimaryLabel("Default Shelf Color:")
        selectedColorLabel = NSTextField(labelWithString: "Default")
        selectedColorLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        selectedColorLabel.textColor = .secondaryLabelColor
        selectedColorLabel.translatesAutoresizingMaskIntoConstraints = false

        colorSwatchBar = ShelfColorSwatchBar(
            selectedColor: settingsStore.settings.defaultShelfColor,
            onSelectColor: { [weak self] color in
                self?.handleColorSelected(color)
            }
        )
        colorSwatchBar.translatesAutoresizingMaskIntoConstraints = false
        colorSwatchBar.setAccessibilityLabel("Default Shelf Color Swatches")
        colorSwatchBar.toolTip = "Choose the default tint color for newly created shelves."

        let colorTrailing = NSStackView(views: [selectedColorLabel, colorSwatchBar])
        colorTrailing.orientation = .horizontal
        colorTrailing.alignment = .centerY
        colorTrailing.spacing = 10
        colorTrailing.translatesAutoresizingMaskIntoConstraints = false

        styleCard.addRow(SettingsUI.makeHorizontalRow(leading: colorLabel, trailing: colorTrailing))
        styleCard.addSeparator()

        let layoutLabel = SettingsUI.makePrimaryLabel("Default Detail View:")
        detailLayoutControl = NSSegmentedControl(
            labels: ["Grid", "List"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(handleDetailLayoutChanged(_:))
        )
        detailLayoutControl.segmentStyle = .rounded
        detailLayoutControl.translatesAutoresizingMaskIntoConstraints = false
        if let gridImg = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Grid") {
            detailLayoutControl.setImage(gridImg, forSegment: 0)
            detailLayoutControl.setImageScaling(.scaleProportionallyDown, forSegment: 0)
        }
        if let listImg = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "List") {
            detailLayoutControl.setImage(listImg, forSegment: 1)
            detailLayoutControl.setImageScaling(.scaleProportionallyDown, forSegment: 1)
        }
        detailLayoutControl.setAccessibilityLabel("Default Detail View Mode")
        detailLayoutControl.toolTip = "Choose whether expanding a shelf opens Grid or List mode by default."
        styleCard.addRow(SettingsUI.makeHorizontalRow(leading: layoutLabel, trailing: detailLayoutControl))

        closeDetailOutsideCheckbox = SettingsUI.makeCheckbox(
            title: "Close Detail View when clicking outside shelf",
            target: self,
            action: #selector(handleCloseOutsideToggled(_:)),
            toolTip: "When off, Detail View stays open across app switches like Dropover 5."
        )
        styleCard.addRow(closeDetailOutsideCheckbox)

        showMetadataCheckbox = SettingsUI.makeCheckbox(
            title: "Show file size & image dimensions metadata",
            target: self,
            action: #selector(handleShowMetadataToggled(_:)),
            toolTip: "Displays byte size, pixel resolution, or PDF page count below item names."
        )
        styleCard.addRow(showMetadataCheckbox)

        stack.addArrangedSubview(styleCard)
        styleCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Edge Docking & Retraction
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Docking & Retraction"))
        let dockCard = SettingsCardView(spacing: 8)

        snapToEdgeCheckbox = SettingsUI.makeCheckbox(
            title: "Snap shelf to screen edge when dragged to border",
            target: self,
            action: #selector(handleSnapToEdgeToggled(_:)),
            toolTip: "Dragging a shelf to an outer left or right monitor border docks it into an edge tab."
        )
        dockCard.addRow(snapToEdgeCheckbox)

        autoRetractCheckbox = SettingsUI.makeCheckbox(
            title: "Auto-retract docked shelves after use",
            target: self,
            action: #selector(handleAutoRetractToggled(_:)),
            toolTip: "Temporarily expanded docked shelves slide back into their edge tab after brief inactivity."
        )
        dockCard.addRow(autoRetractCheckbox)

        stack.addArrangedSubview(dockCard)
        dockCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Feedback & Motion
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Feedback & Motion"))
        let feedbackCard = SettingsCardView(spacing: 8)

        hapticFeedbackCheckbox = SettingsUI.makeCheckbox(
            title: "Haptic feedback (Force Touch Trackpad)",
            target: self,
            action: #selector(handleHapticsToggled(_:)),
            toolTip: "Subtle tactile alignment clicks when summoning, dropping, or snapping shelves."
        )
        feedbackCard.addRow(hapticFeedbackCheckbox)

        soundEffectsCheckbox = SettingsUI.makeCheckbox(
            title: "Subtle sound effects",
            target: self,
            action: #selector(handleSoundsToggled(_:)),
            toolTip: "Plays quiet macOS system feedback tones on drop and Quick Action completion."
        )
        feedbackCard.addRow(soundEffectsCheckbox)

        feedbackCard.addSeparator()

        reduceAnimationsCheckbox = SettingsUI.makeCheckbox(
            title: "Reduce animations (prefer instant crossfades)",
            target: self,
            action: #selector(handleReduceAnimationsToggled(_:)),
            toolTip: "Replaces spring animations and title marquee scrolling with quick crossfades."
        )
        feedbackCard.addRow(reduceAnimationsCheckbox)

        let systemReduceState = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? "On" : "Off"
        let motionNote = SettingsUI.makeHintLabel(
            "Also respects macOS Accessibility Reduce Motion (currently \(systemReduceState)) and Reduce Transparency automatically."
        )
        feedbackCard.addRow(motionNote)

        stack.addArrangedSubview(feedbackCard)
        feedbackCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    public func refreshFromStore() {
        guard isViewLoaded else { return }
        let s = settingsStore.settings

        colorSwatchBar.selectedColor = s.defaultShelfColor
        selectedColorLabel.stringValue = s.defaultShelfColor.displayName

        if let idx = layoutOrder.firstIndex(of: s.defaultDetailLayout) {
            detailLayoutControl.selectedSegment = idx
        }
        closeDetailOutsideCheckbox.state = s.closeDetailOnOutsideClick ? .on : .off
        showMetadataCheckbox.state = s.showItemMetadata ? .on : .off
        snapToEdgeCheckbox.state = s.snapToScreenEdge ? .on : .off
        autoRetractCheckbox.state = s.autoRetractDockedShelves ? .on : .off
        hapticFeedbackCheckbox.state = s.hapticFeedbackEnabled ? .on : .off
        soundEffectsCheckbox.state = s.soundEffectsEnabled ? .on : .off

        let reduceOverride = preferencesDefaults.bool(forKey: Self.reduceAnimationsDefaultsKey)
        ShelfMotion.userReduceAnimations = reduceOverride
        reduceAnimationsCheckbox.state = (reduceOverride || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) ? .on : .off
    }

    // MARK: - Actions

    private func handleColorSelected(_ color: ShelfColor) {
        selectedColorLabel.stringValue = color.displayName
        ShelfFeedback.perform(.sliderDetent)
        settingsStore.update { $0.defaultShelfColor = color }
    }

    @objc private func handleDetailLayoutChanged(_ sender: NSSegmentedControl) {
        let idx = sender.selectedSegment
        guard idx >= 0 && idx < layoutOrder.count else { return }
        settingsStore.update { $0.defaultDetailLayout = layoutOrder[idx] }
    }

    @objc private func handleCloseOutsideToggled(_ sender: NSButton) {
        settingsStore.update { $0.closeDetailOnOutsideClick = (sender.state == .on) }
    }

    @objc private func handleShowMetadataToggled(_ sender: NSButton) {
        settingsStore.update { $0.showItemMetadata = (sender.state == .on) }
    }

    @objc private func handleSnapToEdgeToggled(_ sender: NSButton) {
        settingsStore.update { $0.snapToScreenEdge = (sender.state == .on) }
    }

    @objc private func handleAutoRetractToggled(_ sender: NSButton) {
        settingsStore.update { $0.autoRetractDockedShelves = (sender.state == .on) }
    }

    @objc private func handleHapticsToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        ShelfFeedback.hapticsEnabled = enabled
        if enabled && !isHeadless {
            ShelfFeedback.perform(.sliderDetent)
        }
        settingsStore.update { $0.hapticFeedbackEnabled = enabled }
    }

    @objc private func handleSoundsToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        ShelfFeedback.soundsEnabled = enabled
        settingsStore.update { $0.soundEffectsEnabled = enabled }
    }

    @objc private func handleReduceAnimationsToggled(_ sender: NSButton) {
        let enabled = (sender.state == .on)
        preferencesDefaults.set(enabled, forKey: Self.reduceAnimationsDefaultsKey)
        ShelfMotion.userReduceAnimations = enabled
    }
}
