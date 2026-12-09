import AppKit
import QuickShelfCore

@MainActor
public final class SettingsWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    public enum Tab: String, CaseIterable, Sendable {
        case general
        case triggers
        case appearance
        case ignoredApps
        case shortcuts

        public var title: String {
            switch self {
            case .general: return "General"
            case .triggers: return "Triggers"
            case .appearance: return "Appearance"
            case .ignoredApps: return "Ignored Apps"
            case .shortcuts: return "Shortcuts"
            }
        }

        public var symbolName: String {
            switch self {
            case .general: return "gearshape"
            case .triggers: return "hand.tap"
            case .appearance: return "paintbrush"
            case .ignoredApps: return "app.dashed"
            case .shortcuts: return "command"
            }
        }

        public var preferredHeight: CGFloat {
            switch self {
            case .general: return 460
            case .triggers: return 512
            case .appearance: return 476
            case .ignoredApps: return 476
            case .shortcuts: return 512
            }
        }

        fileprivate var toolbarIdentifier: NSToolbarItem.Identifier {
            NSToolbarItem.Identifier("com.quickshelf.settings.tab.\(rawValue)")
        }
    }

    public static let windowWidth: CGFloat = 540

    public let settingsStore: ShelfSettingsStore
    public let historyStore: ShelfHistoryStore
    public weak var hotkeyManager: GlobalHotkeyManager?
    public private(set) var selectedTab: Tab = .general

    private let isHeadless: Bool
    private let preferencesDefaults: UserDefaults
    private var tabControllers: [Tab: NSViewController] = [:]
    private var activeTabView: NSView?
    private let hostContainerView = NSView()

    public init(
        settingsStore: ShelfSettingsStore,
        historyStore: ShelfHistoryStore,
        hotkeyManager: GlobalHotkeyManager?,
        preferencesDefaults: UserDefaults? = nil,
        isHeadless: Bool = false
    ) {
        self.settingsStore = settingsStore
        self.historyStore = historyStore
        self.hotkeyManager = hotkeyManager
        self.isHeadless = isHeadless
        if let preferencesDefaults {
            self.preferencesDefaults = preferencesDefaults
        } else if isHeadless || HeadlessRuntime.isHeadless() {
            let suiteName = "com.quickshelf.settings-ui.headless.\(UUID().uuidString)"
            self.preferencesDefaults = UserDefaults(suiteName: suiteName) ?? .standard
        } else {
            self.preferencesDefaults = .standard
        }

        let initialRect = NSRect(x: 0, y: 0, width: Self.windowWidth, height: Tab.general.preferredHeight)
        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = Tab.general.title
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .preference
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.moveToActiveSpace]

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("com.quickshelf.settings.toolbar"))
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar

        hostContainerView.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = hostContainerView

        if !effectiveHeadless {
            window.setFrameAutosaveName(NSWindow.FrameAutosaveName("QuickShelfSettingsWindow"))
        }

        selectTab(.general, animated: false)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var effectiveHeadless: Bool {
        isHeadless
            || HeadlessRuntime.isHeadless()
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    public func show(tab: Tab = .general) {
        selectTab(tab, animated: false)
        if let contentView = window?.contentView {
            contentView.layoutSubtreeIfNeeded()
        }

        guard !effectiveHeadless else {
            return
        }

        if let window, !window.isVisible {
            if !window.setFrameUsingName(NSWindow.FrameAutosaveName("QuickShelfSettingsWindow")) {
                window.center()
            }
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    public func selectTab(_ tab: Tab) {
        selectTab(tab, animated: !effectiveHeadless)
    }

    public func contentViewForTab(_ tab: Tab) -> NSView {
        let controller = viewController(for: tab)
        let view = controller.view
        refreshController(controller)
        let targetSize = NSSize(width: Self.windowWidth, height: tab.preferredHeight)
        if view.frame.size != targetSize {
            view.frame = NSRect(origin: .zero, size: targetSize)
        }
        view.layoutSubtreeIfNeeded()
        return view
    }

    public func refreshAllTabs() {
        for controller in tabControllers.values {
            refreshController(controller)
        }
    }

    public func stopActiveShortcutRecording() {
        if let shortcuts = tabControllers[.shortcuts] as? ShortcutsSettingsTab {
            shortcuts.stopAllShortcutRecording()
        }
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        stopActiveShortcutRecording()
        if let window {
            ShelfMotion.cancelWindowFrameAnimation(for: window)
        }
    }

    // MARK: - Private Tab Management

    private func selectTab(_ tab: Tab, animated: Bool) {
        if selectedTab == .shortcuts && tab != .shortcuts {
            stopActiveShortcutRecording()
        }
        selectedTab = tab
        let controller = viewController(for: tab)
        refreshController(controller)

        if let toolbar = window?.toolbar {
            toolbar.selectedItemIdentifier = tab.toolbarIdentifier
        }
        window?.title = tab.title

        activeTabView?.removeFromSuperview()
        let nextView = controller.view
        nextView.translatesAutoresizingMaskIntoConstraints = false
        hostContainerView.addSubview(nextView)
        NSLayoutConstraint.activate([
            nextView.leadingAnchor.constraint(equalTo: hostContainerView.leadingAnchor),
            nextView.trailingAnchor.constraint(equalTo: hostContainerView.trailingAnchor),
            nextView.topAnchor.constraint(equalTo: hostContainerView.topAnchor),
            nextView.bottomAnchor.constraint(equalTo: hostContainerView.bottomAnchor)
        ])
        activeTabView = nextView

        if let window {
            let newContentSize = NSSize(width: Self.windowWidth, height: tab.preferredHeight)
            let newFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: newContentSize)).size
            var targetFrame = window.frame
            targetFrame.origin.y += (targetFrame.size.height - newFrameSize.height)
            targetFrame.size = newFrameSize

            if animated && ShelfMotion.shouldAnimate {
                nextView.wantsLayer = true
                if let tabLayer = nextView.layer {
                    let fade = ShelfMotion.makeBasic(
                        keyPath: "opacity",
                        duration: 0.13,
                        timingFunction: CAMediaTimingFunction(name: .easeOut)
                    )
                    fade.fromValue = 0.0
                    fade.toValue = 1.0
                    tabLayer.opacity = 1.0
                    tabLayer.add(fade, forKey: "quickshelf.settingsTabFade")
                }
                ShelfMotion.animateWindowFrame(window, to: targetFrame, duration: 0.22, dampingFraction: 0.92)
            } else {
                ShelfMotion.cancelWindowFrameAnimation(for: window)
                window.setFrame(targetFrame, display: !effectiveHeadless, animate: false)
            }
            hostContainerView.layoutSubtreeIfNeeded()
        }
    }

    private func viewController(for tab: Tab) -> NSViewController {
        if let existing = tabControllers[tab] {
            return existing
        }
        let created: NSViewController
        switch tab {
        case .general:
            created = GeneralSettingsTab(
                settingsStore: settingsStore,
                historyStore: historyStore,
                preferencesDefaults: preferencesDefaults,
                isHeadless: effectiveHeadless
            )
        case .triggers:
            created = TriggersSettingsTab(
                settingsStore: settingsStore,
                isHeadless: effectiveHeadless
            )
        case .appearance:
            created = AppearanceSettingsTab(
                settingsStore: settingsStore,
                preferencesDefaults: preferencesDefaults,
                isHeadless: effectiveHeadless
            )
        case .ignoredApps:
            created = IgnoredAppsSettingsTab(
                settingsStore: settingsStore,
                isHeadless: effectiveHeadless
            )
        case .shortcuts:
            created = ShortcutsSettingsTab(
                settingsStore: settingsStore,
                hotkeyManager: hotkeyManager,
                isHeadless: effectiveHeadless
            )
        }
        tabControllers[tab] = created
        return created
    }

    private func refreshController(_ controller: NSViewController) {
        if let refreshable = controller as? any SettingsTabRefreshable {
            refreshable.refreshFromStore()
        }
    }

    // MARK: - NSToolbarDelegate

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Tab.allCases.map(\.toolbarIdentifier)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let tab = Tab.allCases.first(where: { $0.toolbarIdentifier == itemIdentifier }) else {
            return nil
        }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = tab.title
        item.paletteLabel = tab.title
        item.toolTip = "\(tab.title) Settings"
        item.image = NSImage(systemSymbolName: tab.symbolName, accessibilityDescription: tab.title)
            ?? NSImage(systemSymbolName: "gearshape", accessibilityDescription: tab.title)
        item.target = self
        item.action = #selector(handleToolbarItemClicked(_:))
        return item
    }

    @objc private func handleToolbarItemClicked(_ sender: NSToolbarItem) {
        guard let tab = Tab.allCases.first(where: { $0.toolbarIdentifier == sender.itemIdentifier }) else {
            return
        }
        selectTab(tab, animated: !effectiveHeadless)
    }
}

// MARK: - Shared Internal Settings Layout Components

@MainActor
internal protocol SettingsTabRefreshable: AnyObject {
    func refreshFromStore()
}

@MainActor
internal final class SettingsCardView: NSView {
    private let stackView: NSStackView

    init(spacing: CGFloat = 10, padding: NSEdgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)) {
        self.stackView = NSStackView()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = spacing
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding.left),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding.right),
            stackView.topAnchor.constraint(equalTo: topAnchor, constant: padding.top),
            stackView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padding.bottom)
        ])

        updateLayerColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func addRow(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
    }

    func addSeparator() {
        let separator = SettingsHairlineView()
        stackView.addArrangedSubview(separator)
        separator.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLayerColors()
    }

    private func updateLayerColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            layer?.backgroundColor = (isDark
                ? NSColor.white.withAlphaComponent(0.055)
                : NSColor.black.withAlphaComponent(0.032)).cgColor
            layer?.borderColor = (isDark
                ? NSColor.white.withAlphaComponent(0.11)
                : NSColor.black.withAlphaComponent(0.09)).cgColor
        }
    }
}

@MainActor
internal final class SettingsHairlineView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        heightAnchor.constraint(equalToConstant: 1).isActive = true
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        }
    }
}

@MainActor
internal enum SettingsUI {
    static func makeSectionHeader(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func makeHintLabel(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        label.textColor = .tertiaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func makePrimaryLabel(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }

    static func makeCheckbox(
        title: String,
        target: AnyObject,
        action: Selector,
        accessibilityLabel: String? = nil,
        toolTip: String? = nil
    ) -> NSButton {
        let button = NSButton(checkboxWithTitle: title, target: target, action: action)
        button.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.setAccessibilityLabel(accessibilityLabel ?? title)
        if let toolTip {
            button.toolTip = toolTip
        }
        return button
    }

    static func makeHorizontalRow(leading: NSView, trailing: NSView) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        leading.translatesAutoresizingMaskIntoConstraints = false
        trailing.translatesAutoresizingMaskIntoConstraints = false

        leading.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        leading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        trailing.setContentHuggingPriority(.required, for: .horizontal)
        trailing.setContentCompressionResistancePriority(.required, for: .horizontal)

        container.addSubview(leading)
        container.addSubview(trailing)

        let tightHeight = container.heightAnchor.constraint(equalToConstant: 1)
        tightHeight.priority = .fittingSizeCompression

        NSLayoutConstraint.activate([
            leading.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            leading.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            leading.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
            leading.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),

            trailing.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: 12),
            trailing.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            trailing.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor),
            trailing.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),

            tightHeight
        ])

        return container
    }

    static func makeRootStack(in container: NSView, spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -16)
        ])
        return stack
    }
}
