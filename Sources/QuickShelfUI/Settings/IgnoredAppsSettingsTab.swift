import AppKit
import QuickShelfCore
import UniformTypeIdentifiers

@MainActor
public final class IgnoredAppsSettingsTab: NSViewController, NSTableViewDataSource, NSTableViewDelegate, SettingsTabRefreshable {
    private struct SuggestionApp {
        let name: String
        let bundleID: String
    }

    private static let suggestedApps: [SuggestionApp] = [
        SuggestionApp(name: "Figma", bundleID: "com.figma.Desktop"),
        SuggestionApp(name: "Photoshop", bundleID: "com.adobe.Photoshop"),
        SuggestionApp(name: "Illustrator", bundleID: "com.adobe.illustrator"),
        SuggestionApp(name: "Blender", bundleID: "org.blenderfoundation.blender"),
        SuggestionApp(name: "Xcode", bundleID: "com.apple.dt.Xcode"),
        SuggestionApp(name: "Final Cut", bundleID: "com.apple.FinalCut")
    ]

    private static let friendlyNames: [String: String] = [
        "com.figma.Desktop": "Figma",
        "com.adobe.Photoshop": "Adobe Photoshop",
        "com.adobe.illustrator": "Adobe Illustrator",
        "org.blenderfoundation.blender": "Blender",
        "com.bohemiancoding.sketch3": "Sketch",
        "com.apple.FinalCut": "Final Cut Pro",
        "com.apple.dt.Xcode": "Xcode"
    ]

    private let settingsStore: ShelfSettingsStore
    private let isHeadless: Bool

    internal private(set) var tableView: NSTableView!
    internal private(set) var addAppButton: NSButton!
    internal private(set) var addRunningPopup: NSPopUpButton!
    internal private(set) var removeButton: NSButton!
    internal private(set) var ignoreFullScreenCheckbox: NSButton!
    private var suggestionButtons: [String: NSButton] = [:]

    private var ignoredIDs: [String] = []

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
        let root = NSView(frame: NSRect(x: 0, y: 0, width: SettingsWindowController.windowWidth, height: 476))
        self.view = root
        buildUI(in: root)
        refreshFromStore()
    }

    private func buildUI(in root: NSView) {
        let stack = SettingsUI.makeRootStack(in: root, spacing: 11)

        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Ignored Applications"))
        let intro = SettingsUI.makeHintLabel(
            "Shake and Modifier drag triggers are paused while any app below is frontmost."
        )
        stack.addArrangedSubview(intro)
        intro.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Table card
        let tableCard = SettingsCardView(spacing: 8, padding: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.heightAnchor.constraint(equalToConstant: 172).isActive = true

        tableView = NSTableView()
        tableView.headerView = nil
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.backgroundColor = .clear
        tableView.rowHeight = 30
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.selectionHighlightStyle = .regular
        tableView.allowsEmptySelection = true
        tableView.allowsMultipleSelection = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel("Ignored Applications List")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("IgnoredAppColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle

        scrollView.documentView = tableView
        tableCard.addRow(scrollView)
        tableCard.addSeparator()

        addAppButton = NSButton(title: "+ Add App…", target: self, action: #selector(handleAddAppFromPanel(_:)))
        addAppButton.bezelStyle = .rounded
        addAppButton.controlSize = .small
        addAppButton.translatesAutoresizingMaskIntoConstraints = false
        addAppButton.setAccessibilityLabel("Add Installed Application")
        addAppButton.toolTip = "Choose a .app bundle from Applications."

        addRunningPopup = NSPopUpButton(frame: .zero, pullsDown: true)
        addRunningPopup.controlSize = .small
        addRunningPopup.translatesAutoresizingMaskIntoConstraints = false
        addRunningPopup.setAccessibilityLabel("Add Running Application")
        addRunningPopup.toolTip = "Pick a currently running application to ignore."
        addRunningPopup.target = self
        addRunningPopup.action = #selector(handleAddRunningAppSelected(_:))

        removeButton = NSButton(title: "Remove", target: self, action: #selector(handleRemoveSelected(_:)))
        removeButton.bezelStyle = .rounded
        removeButton.controlSize = .small
        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.setAccessibilityLabel("Remove Selected Application")
        removeButton.toolTip = "Remove the selected application from the ignored list."

        let leftButtons = NSStackView(views: [addAppButton, addRunningPopup])
        leftButtons.orientation = .horizontal
        leftButtons.alignment = .centerY
        leftButtons.spacing = 8
        leftButtons.translatesAutoresizingMaskIntoConstraints = false

        tableCard.addRow(SettingsUI.makeHorizontalRow(leading: leftButtons, trailing: removeButton))
        stack.addArrangedSubview(tableCard)
        tableCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Quick-add suggestions card
        stack.addArrangedSubview(SettingsUI.makeSectionHeader("Quick-Add Suggestions"))
        let chipsCard = SettingsCardView(spacing: 8)

        let row1 = NSStackView()
        row1.orientation = .horizontal
        row1.alignment = .centerY
        row1.spacing = 8
        row1.translatesAutoresizingMaskIntoConstraints = false

        let row2 = NSStackView()
        row2.orientation = .horizontal
        row2.alignment = .centerY
        row2.spacing = 8
        row2.translatesAutoresizingMaskIntoConstraints = false

        for (index, suggestion) in Self.suggestedApps.enumerated() {
            let chip = NSButton(title: suggestion.name, target: self, action: #selector(handleSuggestionChipTapped(_:)))
            chip.bezelStyle = .recessed
            chip.setButtonType(.pushOnPushOff)
            chip.controlSize = .small
            chip.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
            chip.identifier = NSUserInterfaceItemIdentifier(suggestion.bundleID)
            chip.translatesAutoresizingMaskIntoConstraints = false
            chip.setAccessibilityLabel("Toggle ignore \(suggestion.name)")
            chip.toolTip = suggestion.bundleID
            suggestionButtons[suggestion.bundleID] = chip
            if index < 3 {
                row1.addArrangedSubview(chip)
            } else {
                row2.addArrangedSubview(chip)
            }
        }

        chipsCard.addRow(row1)
        chipsCard.addRow(row2)
        stack.addArrangedSubview(chipsCard)
        chipsCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Full-Screen Card
        let fullScreenCard = SettingsCardView(spacing: 6)
        ignoreFullScreenCheckbox = SettingsUI.makeCheckbox(
            title: "Disable triggers in Full-Screen apps & games",
            target: self,
            action: #selector(handleIgnoreFullScreenToggled(_:)),
            toolTip: "Automatically suppresses Shake and Modifier triggers whenever a Full-Screen Space is active."
        )
        fullScreenCard.addRow(ignoreFullScreenCheckbox)
        stack.addArrangedSubview(fullScreenCard)
        fullScreenCard.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    public func refreshFromStore() {
        guard isViewLoaded else { return }
        let s = settingsStore.settings
        ignoredIDs = s.ignoredBundleIdentifiers
        tableView.reloadData()
        updateRemoveButtonState()
        rebuildRunningAppsMenu()

        let ignoredSet = Set(ignoredIDs)
        for suggestion in Self.suggestedApps {
            guard let chip = suggestionButtons[suggestion.bundleID] else { continue }
            let isIgnored = ignoredSet.contains(suggestion.bundleID)
            chip.state = isIgnored ? .on : .off
            chip.title = isIgnored ? "✓ \(suggestion.name)" : "+ \(suggestion.name)"
        }

        ignoreFullScreenCheckbox.state = s.ignoreFullScreenApps ? .on : .off
    }

    public func addBundleIdentifier(_ bundleID: String) {
        let cleaned = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        settingsStore.update { settings in
            if !settings.ignoredBundleIdentifiers.contains(cleaned) {
                settings.ignoredBundleIdentifiers.append(cleaned)
            }
        }
        refreshFromStore()
    }

    public func removeBundleIdentifier(_ bundleID: String) {
        settingsStore.update { settings in
            settings.ignoredBundleIdentifiers.removeAll { $0 == bundleID }
        }
        refreshFromStore()
    }

    private func updateRemoveButtonState() {
        let selectedRow = tableView.selectedRow
        removeButton.isEnabled = (selectedRow >= 0 && selectedRow < ignoredIDs.count)
    }

    private func rebuildRunningAppsMenu() {
        addRunningPopup.removeAllItems()
        addRunningPopup.addItem(withTitle: "Add Running App…")

        let existing = Set(ignoredIDs)
        let ownBundleID = Bundle.main.bundleIdentifier
        let running = NSWorkspace.shared.runningApplications
            .filter { app in
                app.activationPolicy == .regular
                    && app.bundleIdentifier != nil
                    && app.bundleIdentifier != ownBundleID
                    && !existing.contains(app.bundleIdentifier!)
            }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }

        if running.isEmpty {
            let emptyItem = NSMenuItem(title: "No Other Running Apps", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            addRunningPopup.menu?.addItem(emptyItem)
        } else {
            for app in running {
                guard let bundleID = app.bundleIdentifier else { continue }
                let title = app.localizedName ?? bundleID
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.representedObject = bundleID
                if let icon = app.icon {
                    let sized = icon.copy() as? NSImage ?? icon
                    sized.size = NSSize(width: 16, height: 16)
                    item.image = sized
                }
                addRunningPopup.menu?.addItem(item)
            }
        }
    }

    // MARK: - NSTableViewDataSource / Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        ignoredIDs.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < ignoredIDs.count else { return nil }
        let bundleID = ignoredIDs[row]
        let cellID = NSUserInterfaceItemIdentifier("IgnoredAppCell")
        let cell: IgnoredAppRowCellView
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? IgnoredAppRowCellView {
            cell = reused
        } else {
            cell = IgnoredAppRowCellView()
            cell.identifier = cellID
        }

        let resolved = resolveAppInfo(for: bundleID)
        cell.configure(icon: resolved.icon, tintColor: resolved.tintColor, name: resolved.name, bundleID: bundleID)
        return cell
    }

    public func tableViewSelectionDidChange(_ notification: Notification) {
        updateRemoveButtonState()
    }

    private static let fallbackSymbols: [String: (symbol: String, tint: NSColor)] = [
        "com.figma.Desktop": ("paintbrush.pointed.fill", .systemPurple),
        "com.adobe.Photoshop": ("photo.artframe", .systemBlue),
        "com.adobe.illustrator": ("pencil.and.outline", .systemOrange),
        "org.blenderfoundation.blender": ("cube.fill", .systemOrange),
        "com.bohemiancoding.sketch3": ("diamond.fill", .systemYellow),
        "com.apple.FinalCut": ("film.fill", .systemIndigo),
        "com.apple.dt.Xcode": ("hammer.fill", .systemBlue)
    ]

    private func resolveAppInfo(for bundleID: String) -> (name: String, icon: NSImage, tintColor: NSColor?) {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: appURL.path)
                .replacingOccurrences(of: ".app", with: "")
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            return (name, icon, nil)
        }
        let fallbackName = Self.friendlyNames[bundleID]
            ?? bundleID.split(separator: ".").last.map(String.init)
            ?? bundleID
        let spec = Self.fallbackSymbols[bundleID] ?? ("macwindow", .secondaryLabelColor)
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let fallbackIcon = NSImage(systemSymbolName: spec.symbol, accessibilityDescription: fallbackName)?
            .withSymbolConfiguration(config)
            ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: fallbackName)?.withSymbolConfiguration(config)
            ?? NSImage()
        fallbackIcon.isTemplate = true
        return (fallbackName, fallbackIcon, spec.tint)
    }

    // MARK: - Actions

    @objc private func handleAddAppFromPanel(_ sender: NSButton) {
        guard !isHeadless && !HeadlessRuntime.isHeadless() else { return }
        let panel = NSOpenPanel()
        panel.title = "Select Application to Ignore"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)

        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let bundleID = Bundle(url: url)?.bundleIdentifier {
                addBundleIdentifier(bundleID)
            }
        }
    }

    @objc private func handleAddRunningAppSelected(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem,
              let bundleID = item.representedObject as? String else {
            return
        }
        addBundleIdentifier(bundleID)
    }

    @objc private func handleRemoveSelected(_ sender: NSButton) {
        let row = tableView.selectedRow
        guard row >= 0 && row < ignoredIDs.count else { return }
        let bundleID = ignoredIDs[row]
        removeBundleIdentifier(bundleID)
    }

    @objc private func handleSuggestionChipTapped(_ sender: NSButton) {
        guard let bundleID = sender.identifier?.rawValue else { return }
        if ignoredIDs.contains(bundleID) {
            removeBundleIdentifier(bundleID)
        } else {
            addBundleIdentifier(bundleID)
        }
    }

    @objc private func handleIgnoreFullScreenToggled(_ sender: NSButton) {
        settingsStore.update { $0.ignoreFullScreenApps = (sender.state == .on) }
    }
}

@MainActor
private final class IgnoredAppRowCellView: NSTableCellView {
    private let appIconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let bundleLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        appIconView.translatesAutoresizingMaskIntoConstraints = false
        appIconView.imageScaling = .scaleProportionallyDown

        nameLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        nameLabel.textColor = .labelColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        nameLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        bundleLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        bundleLabel.textColor = .tertiaryLabelColor
        bundleLabel.lineBreakMode = .byTruncatingMiddle
        bundleLabel.alignment = .right
        bundleLabel.translatesAutoresizingMaskIntoConstraints = false
        bundleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        addSubview(appIconView)
        addSubview(nameLabel)
        addSubview(bundleLabel)

        NSLayoutConstraint.activate([
            appIconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            appIconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            appIconView.widthAnchor.constraint(equalToConstant: 20),
            appIconView.heightAnchor.constraint(equalToConstant: 20),

            nameLabel.leadingAnchor.constraint(equalTo: appIconView.trailingAnchor, constant: 8),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            bundleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 10),
            bundleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            bundleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(icon: NSImage, tintColor: NSColor?, name: String, bundleID: String) {
        appIconView.image = icon
        appIconView.contentTintColor = tintColor
        nameLabel.stringValue = name
        bundleLabel.stringValue = bundleID
    }
}
