import AppKit
import Foundation
import QuickShelfCore

public enum CommandBarCategory: String, Sendable, Equatable {
    case quickAction
    case shelf
    case color
    case openWith
}

public struct CommandBarEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String?
    public let symbolName: String
    public let shortcutHint: String?
    public let category: CommandBarCategory
    public let swatchColor: ShelfColor?
    public let isEnabled: Bool

    public init(
        id: String,
        title: String,
        subtitle: String? = nil,
        symbolName: String,
        shortcutHint: String? = nil,
        category: CommandBarCategory,
        swatchColor: ShelfColor? = nil,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.symbolName = symbolName
        self.shortcutHint = shortcutHint
        self.category = category
        self.swatchColor = swatchColor
        self.isEnabled = isEnabled
    }
}

@MainActor
public final class CommandBarPopover: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public static let preferredWidth: CGFloat = ShelfAppearance.commandBarWidth
    public static let maxHeight: CGFloat = 300.0
    public static let rowHeight: CGFloat = 32.0

    public let surfaceView: ShelfSurfaceView
    public let contentView: NSView

    public private(set) var isShown: Bool = false
    public private(set) var allEntries: [CommandBarEntry] = []
    public private(set) var filteredEntries: [CommandBarEntry] = []
    public private(set) var selectedIndex: Int = 0
    public var isHeadlessOverride: Bool?

    public var onExecute: ((CommandBarEntry) -> Void)?
    public var onDismissed: (() -> Void)?

    private let searchContainer = NSView()
    private let searchIcon = PassThroughImageView(frame: .zero)
    private let searchField = NSTextField()
    private let divider = NonHitTestingView()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = PassThroughTextField(frame: .zero)

    private var popoverPanel: CommandBarPanel?
    private weak var ownerWindow: NSWindow?

    private var isHeadless: Bool {
        if let override = isHeadlessOverride {
            return override
        }
        return HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    public override init() {
        self.surfaceView = ShelfSurfaceView(cornerRadius: 14, shelfColor: .neutral)
        let host = CommandBarHostView(frame: NSRect(x: 0, y: 0, width: Self.preferredWidth, height: 260))
        host.autoresizingMask = [.width, .height]
        self.contentView = host
        super.init()
        host.onAppearanceChanged = { [weak self] in
            self?.refreshDividerColor()
        }
        setupUI()
        refreshDividerColor()
    }

    // MARK: - Fuzzy Search Engine

    /// Case- and diacritic-insensitive subsequence fuzzy scorer with prefix & word-boundary bonuses.
    public static func fuzzyScore(query: String, candidate: String) -> Int? {
        let normalizedQuery = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        if normalizedQuery.isEmpty {
            return 1
        }

        let normalizedCandidate = candidate
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        if normalizedCandidate.isEmpty {
            return nil
        }

        if normalizedCandidate == normalizedQuery {
            return 10_000
        }
        if normalizedCandidate.hasPrefix(normalizedQuery) {
            return 5_000 - normalizedCandidate.count
        }

        let queryChars = Array(normalizedQuery)
        let candidateChars = Array(normalizedCandidate)

        var qIdx = 0
        var score = 0
        var consecutiveStreak = 0

        for (cIdx, ch) in candidateChars.enumerated() {
            if qIdx < queryChars.count && ch == queryChars[qIdx] {
                score += 20
                if cIdx == 0 {
                    score += 40
                } else {
                    let prev = candidateChars[cIdx - 1]
                    if prev == " " || prev == ":" || prev == "/" || prev == "-" || prev == "_" {
                        score += 30
                    }
                }
                consecutiveStreak += 1
                score += consecutiveStreak * 12
                qIdx += 1
                if qIdx == queryChars.count {
                    break
                }
            } else {
                consecutiveStreak = 0
            }
        }

        guard qIdx == queryChars.count else { return nil }
        return max(1, score - candidateChars.count)
    }

    public static func filter(entries: [CommandBarEntry], query: String) -> [CommandBarEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return entries.filter(\.isEnabled)
        }

        let scored: [(entry: CommandBarEntry, score: Int, originalIndex: Int)] = entries
            .enumerated()
            .compactMap { index, entry in
                guard entry.isEnabled else { return nil }
                let titleScore = fuzzyScore(query: trimmed, candidate: entry.title)
                let subScore = entry.subtitle.flatMap { fuzzyScore(query: trimmed, candidate: $0) }.map { $0 - 50 }
                guard let best = [titleScore, subScore].compactMap({ $0 }).max() else {
                    return nil
                }
                return (entry, best, index)
            }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                return lhs.originalIndex < rhs.originalIndex
            }
            .map(\.entry)
    }

    // MARK: - Public Control

    public func updateEntries(_ entries: [CommandBarEntry], query: String = "") {
        allEntries = entries
        searchField.stringValue = query
        applyFilter(query: query)
    }

    public func show(
        anchoredTo anchorView: NSView,
        entries: [CommandBarEntry],
        shelfColor: ShelfColor = .neutral
    ) {
        surfaceView.shelfColor = shelfColor
        allEntries = entries
        searchField.stringValue = ""
        applyFilter(query: "")
        isShown = true

        guard !isHeadless, let parentWindow = anchorView.window else {
            return
        }
        ownerWindow = parentWindow

        let desiredHeight = computedHeight(forRowCount: filteredEntries.count)
        let anchorRectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorRectOnScreen = parentWindow.convertToScreen(anchorRectInWindow)

        let x = anchorRectOnScreen.midX - Self.preferredWidth * 0.5
        let y = anchorRectOnScreen.minY - desiredHeight - 6
        let rawFrame = NSRect(x: x, y: y, width: Self.preferredWidth, height: desiredHeight)

        let screenFrame = parentWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? rawFrame
        let clampedFrame = ShelfPositioner.clampFrame(rawFrame, into: [screenFrame], edgeInset: 8)

        let panel = ensurePanel(frame: clampedFrame, ownerLevel: parentWindow.level)
        ShelfMotion.cancelWindowFrameAnimation(for: panel)
        panel.setFrame(clampedFrame, display: true)
        contentView.frame = NSRect(origin: .zero, size: clampedFrame.size)
        panel.contentView = contentView
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)

        if ShelfMotion.shouldAnimate, let rootLayer = contentView.layer {
            let startTransform = ShelfMotion.centeredTransform(for: rootLayer, scale: 0.96, translateY: 6.0)
            let spring = ShelfMotion.makeSpring(keyPath: "transform", mass: 1.0, stiffness: 420, damping: 26)
            spring.fromValue = NSValue(caTransform3D: startTransform)
            spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
            let fade = ShelfMotion.makeBasic(
                keyPath: "opacity",
                duration: 0.12,
                timingFunction: CAMediaTimingFunction(name: .easeOut)
            )
            fade.fromValue = 0.0
            fade.toValue = 1.0
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            rootLayer.transform = CATransform3DIdentity
            rootLayer.opacity = 1.0
            rootLayer.add(spring, forKey: "quickshelf.commandBar.popIn")
            rootLayer.add(fade, forKey: "quickshelf.commandBar.fadeIn")
            CATransaction.commit()
        }
    }

    public func dismiss() {
        let wasShown = isShown
        isShown = false
        if let panel = popoverPanel {
            ShelfMotion.cancelWindowFrameAnimation(for: panel)
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
            popoverPanel = nil
        }
        if let ownerWindow, !isHeadless {
            ownerWindow.makeKey()
        }
        ownerWindow = nil
        if wasShown {
            onDismissed?()
        }
    }

    public func setQuery(_ query: String) {
        searchField.stringValue = query
        applyFilter(query: query)
    }

    public func moveSelection(delta: Int) {
        guard !filteredEntries.isEmpty else {
            selectedIndex = 0
            return
        }
        let count = filteredEntries.count
        selectedIndex = (selectedIndex + delta % count + count) % count
        tableView.selectRowIndexes(IndexSet(integer: selectedIndex), byExtendingSelection: false)
        tableView.scrollRowToVisible(selectedIndex)
        tableView.reloadData()
    }

    @discardableResult
    public func executeSelected() -> CommandBarEntry? {
        guard selectedIndex >= 0 && selectedIndex < filteredEntries.count else {
            return nil
        }
        let chosen = filteredEntries[selectedIndex]
        dismiss()
        onExecute?(chosen)
        return chosen
    }

    public func teardown() {
        dismiss()
        surfaceView.teardown()
        onExecute = nil
        onDismissed = nil
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        applyFilter(query: searchField.stringValue)
    }

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            moveSelection(delta: 1)
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            moveSelection(delta: -1)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            _ = executeSelected()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            dismiss()
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource & NSTableViewDelegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        filteredEntries.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < filteredEntries.count else { return nil }
        let entry = filteredEntries[row]
        let identifier = NSUserInterfaceItemIdentifier("CommandBarRow")
        let rowView = (tableView.makeView(withIdentifier: identifier, owner: self) as? CommandBarRowView)
            ?? CommandBarRowView(identifier: identifier)
        rowView.configure(entry: entry, isSelected: row == selectedIndex)
        return rowView
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        Self.rowHeight
    }

    @objc private func handleTableRowClicked() {
        let clicked = tableView.clickedRow
        guard clicked >= 0 && clicked < filteredEntries.count else { return }
        selectedIndex = clicked
        _ = executeSelected()
    }

    // MARK: - Private Layout & Helpers

    private func applyFilter(query: String) {
        filteredEntries = Self.filter(entries: allEntries, query: query)
        selectedIndex = 0
        emptyLabel.isHidden = !filteredEntries.isEmpty
        scrollView.isHidden = filteredEntries.isEmpty
        tableView.reloadData()
        if !filteredEntries.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        }
        if let panel = popoverPanel, !isHeadless {
            let newHeight = computedHeight(forRowCount: filteredEntries.count)
            var frame = panel.frame
            let delta = newHeight - frame.height
            if abs(delta) > 0.5 {
                frame.origin.y -= delta
                frame.size.height = newHeight
                ShelfMotion.animateWindowFrame(panel, to: frame, duration: 0.16, dampingFraction: 0.94)
            }
        }
    }

    private func computedHeight(forRowCount count: Int) -> CGFloat {
        let headerHeight: CGFloat = 40
        let padding: CGFloat = 12
        let bodyHeight = count == 0 ? 44 : min(CGFloat(count) * Self.rowHeight, Self.maxHeight - headerHeight - padding)
        return min(Self.maxHeight, headerHeight + bodyHeight + padding)
    }

    private func ensurePanel(frame: NSRect, ownerLevel: NSWindow.Level) -> CommandBarPanel {
        if let existing = popoverPanel {
            existing.level = NSWindow.Level(rawValue: min(NSWindow.Level.popUpMenu.rawValue - 1, ownerLevel.rawValue + 1))
            return existing
        }
        let panel = CommandBarPanel(contentRect: frame)
        // P0-10: Always float above ShelfPanel while staying strictly below .popUpMenu
        panel.level = NSWindow.Level(rawValue: min(NSWindow.Level.popUpMenu.rawValue - 1, ownerLevel.rawValue + 1))
        panel.onResignKey = { [weak self] in
            self?.dismiss()
        }
        panel.onEscape = { [weak self] in
            self?.dismiss()
        }
        popoverPanel = panel
        return panel
    }

    private func setupUI() {
        contentView.wantsLayer = true
        contentView.autoresizingMask = [.width, .height]

        surfaceView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(surfaceView)

        searchContainer.translatesAutoresizingMaskIntoConstraints = false

        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search commands")
        searchIcon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        searchIcon.contentTintColor = .secondaryLabelColor

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        searchField.textColor = .labelColor
        searchField.placeholderString = "Type a command…"
        searchField.delegate = self
        searchField.setAccessibilityLabel("Command bar search")

        searchContainer.addSubview(searchIcon)
        searchContainer.addSubview(searchField)

        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("CommandColumn"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(handleTableRowClicked)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = tableView

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isEditable = false
        emptyLabel.isSelectable = false
        emptyLabel.isBezeled = false
        emptyLabel.isBordered = false
        emptyLabel.drawsBackground = false
        emptyLabel.alignment = .center
        emptyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.stringValue = "No matching commands"
        emptyLabel.isHidden = true

        let container = surfaceView.contentContainer
        container.addSubview(searchContainer)
        container.addSubview(divider)
        container.addSubview(scrollView)
        container.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            surfaceView.topAnchor.constraint(equalTo: contentView.topAnchor),
            surfaceView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            surfaceView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            surfaceView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            searchContainer.topAnchor.constraint(equalTo: container.topAnchor, constant: 4),
            searchContainer.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            searchContainer.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            searchContainer.heightAnchor.constraint(equalToConstant: 34),

            searchIcon.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor, constant: 2),
            searchIcon.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),
            searchIcon.widthAnchor.constraint(equalToConstant: 15),
            searchIcon.heightAnchor.constraint(equalToConstant: 15),

            searchField.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor),
            searchField.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),

            divider.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 2),
            divider.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            divider.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            divider.heightAnchor.constraint(equalToConstant: 1),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -6),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),

            emptyLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            emptyLabel.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 16)
        ])
    }

    private func refreshDividerColor() {
        contentView.effectiveAppearance.performAsCurrentDrawingAppearance {
            divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }
}

@MainActor
private final class CommandBarHostView: NSView {
    var onAppearanceChanged: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChanged?()
    }
}

@MainActor
private final class CommandBarPanel: NSPanel {
    var onResignKey: (() -> Void)?
    var onEscape: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

@MainActor
private final class CommandBarRowView: NSView {
    private let iconView = PassThroughImageView(frame: .zero)
    private let colorDot = NonHitTestingView()
    private let titleLabel = PassThroughTextField(frame: .zero)
    private let shortcutLabel = PassThroughTextField(frame: .zero)
    private var isSelectedRow: Bool = false
    private var swatchColor: ShelfColor?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: NSRect(x: 0, y: 0, width: CommandBarPopover.preferredWidth - 12, height: CommandBarPopover.rowHeight))
        self.identifier = identifier
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var mouseDownCanMoveWindow: Bool { false }

    func configure(entry: CommandBarEntry, isSelected: Bool) {
        isSelectedRow = isSelected
        swatchColor = entry.swatchColor
        titleLabel.stringValue = entry.title
        shortcutLabel.stringValue = entry.shortcutHint ?? ""
        shortcutLabel.isHidden = (entry.shortcutHint == nil || entry.shortcutHint?.isEmpty == true)

        if let swatch = entry.swatchColor {
            colorDot.isHidden = false
            iconView.isHidden = true
            colorDot.layer?.backgroundColor = ShelfColorPalette.swatchColor(for: swatch).cgColor
        } else {
            colorDot.isHidden = true
            iconView.isHidden = false
            iconView.image = NSImage(systemSymbolName: entry.symbolName, accessibilityDescription: entry.title)
        }

        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(entry.title)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 7.0
        layer?.masksToBounds = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)

        colorDot.translatesAutoresizingMaskIntoConstraints = false
        colorDot.wantsLayer = true
        colorDot.layer?.cornerRadius = 5.5
        colorDot.isHidden = true

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.isBezeled = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        shortcutLabel.translatesAutoresizingMaskIntoConstraints = false
        shortcutLabel.isEditable = false
        shortcutLabel.isSelectable = false
        shortcutLabel.isBezeled = false
        shortcutLabel.isBordered = false
        shortcutLabel.drawsBackground = false
        shortcutLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium)
        shortcutLabel.alignment = .right
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)

        addSubview(iconView)
        addSubview(colorDot)
        addSubview(titleLabel)
        addSubview(shortcutLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            colorDot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            colorDot.centerYAnchor.constraint(equalTo: centerYAnchor),
            colorDot.widthAnchor.constraint(equalToConstant: 11),
            colorDot.heightAnchor.constraint(equalToConstant: 11),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: shortcutLabel.leadingAnchor, constant: -8),

            shortcutLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            shortcutLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedRow {
                layer?.backgroundColor = NSColor.controlAccentColor.cgColor
                titleLabel.textColor = .white
                shortcutLabel.textColor = NSColor.white.withAlphaComponent(0.8)
                iconView.contentTintColor = .white
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                titleLabel.textColor = .labelColor
                shortcutLabel.textColor = .tertiaryLabelColor
                iconView.contentTintColor = .secondaryLabelColor
            }
            if let swatchColor {
                colorDot.layer?.backgroundColor = ShelfColorPalette.swatchColor(for: swatchColor).cgColor
            }
        }
    }
}
