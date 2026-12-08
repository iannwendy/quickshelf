import AppKit
import Foundation
import QuickShelfCore

@MainActor
public protocol ShelfDraggingSource: AnyObject {
    var sourceShelfID: ShelfID { get }
}

@MainActor
public final class ShelfDetailView: NSView,
    ShelfDraggingSource,
    NSCollectionViewDataSource,
    NSCollectionViewDelegate,
    NSCollectionViewDelegateFlowLayout,
    NSTableViewDataSource,
    NSTableViewDelegate,
    NSSearchFieldDelegate,
    NSTextFieldDelegate {

    public static let allowedOpenURLSchemes: Set<String> = ["http", "https", "mailto"]

    public let sourceShelfID: ShelfID

    public var layoutMode: DetailLayoutMode = .grid {
        didSet {
            guard oldValue != layoutMode else { return }
            layoutSegmentedControl.selectedSegment = layoutMode == .grid ? 0 : 1
            applyLayoutModeVisibility()
            reloadDisplayedContent()
            onLayoutModeChanged?(layoutMode)
        }
    }

    public var shelfColor: ShelfColor = .neutral {
        didSet {
            guard oldValue != shelfColor else { return }
            reloadDisplayedContent()
        }
    }

    public var showItemMetadata: Bool = true {
        didSet {
            guard oldValue != showItemMetadata else { return }
            reloadDisplayedContent()
        }
    }

    public private(set) var allItems: [ShelfItem] = []
    public private(set) var displayedItems: [ShelfItem] = []
    public private(set) var selectedItemIDs: Set<ShelfItemID> = []
    public private(set) var metadataByItemID: [ShelfItemID: FileMetadata] = [:]
    public private(set) var isInlineRenaming: Bool = false
    public private(set) var isSearchVisible: Bool = false

    public var searchQuery: String {
        get { searchField.stringValue }
        set {
            searchField.stringValue = newValue
            if !newValue.isEmpty && !isSearchVisible {
                setSearchVisible(true)
            }
            applyFilterAndReload()
            updateFooterAndSelectionSummary()
        }
    }

    public var onBeginDrag: (([ShelfItemID], NSEvent) -> Void)?
    public var onRemoveItems: (([ShelfItemID]) -> Void)?
    public var onClearAll: ((_ keepOpen: Bool) -> Void)?
    public var onQuickLook: (([ShelfItemID]) -> Void)?
    public var onOpenCommandBar: (() -> Void)?
    public var onMoveToTrash: (([ShelfItemID]) -> Void)?
    public var onOpenWithApp: (([ShelfItemID], URL) -> Void)?
    public var onFileRenamed: ((_ itemID: ShelfItemID, _ newURL: URL) -> Void)?
    public var onSelectionChanged: ((Set<ShelfItemID>) -> Void)?
    public var onLayoutModeChanged: ((DetailLayoutMode) -> Void)?
    public var onErrorMessage: ((String) -> Void)?
    public var onStatusToast: ((String) -> Void)?

    // Exposed for deterministic testing
    public private(set) var lastOpenedURLsForTesting: [URL] = []

    private var isHeadless: Bool {
        HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    // Toolbar controls
    private let toolbarRow = NSView()
    private let layoutSegmentedControl = NonMovableSegmentedControl()
    private let selectionInfoLabel = PassThroughTextField.makeLabel("")
    private let searchToggleButton = NonMovableControlButton(frame: .zero)

    // Search row
    private let searchContainer = NSView()
    private let searchField = NSSearchField()
    private var searchHeightConstraint: NSLayoutConstraint!

    // Inline rename bar
    private let renameContainer = NSView()
    private let renameLabel = PassThroughTextField.makeLabel("Rename:")
    private let renameField = NSTextField()
    private var renameHeightConstraint: NSLayoutConstraint!
    private var renamingItemID: ShelfItemID?
    private var renamingOriginalURL: URL?

    // Virtualized Grid
    private let gridScrollView = NSScrollView()
    private let collectionView = NSCollectionView()
    private let gridLayout = NSCollectionViewFlowLayout()

    // Virtualized List
    private let listScrollView = NSScrollView()
    private let tableView = NSTableView()

    // Empty search / empty state
    private let emptyFilterLabel = PassThroughTextField.makeLabel("No matching items")

    // Footer bar
    private let footerDivider = NonHitTestingView()
    private let footerRow = NSView()
    private let footerSummaryLabel = PassThroughTextField.makeLabel("")
    private let clearButton = NonMovableControlButton(frame: .zero)
    private let actionsButton = NonMovableControlButton(frame: .zero)

    private var selectionAnchorID: ShelfItemID?
    private var selectionFocusID: ShelfItemID?
    private var metadataTasks: [ShelfItemID: Task<Void, Never>] = [:]
    private var renameTask: Task<Void, Never>?
    private var isClosed: Bool = false

    private static let gridItemIdentifier = NSUserInterfaceItemIdentifier("ShelfDetailGridItem")
    private static let listRowIdentifier = NSUserInterfaceItemIdentifier("ShelfDetailListRow")

    public init(shelfID: ShelfID, layoutMode: DetailLayoutMode = .grid) {
        self.sourceShelfID = shelfID
        self.layoutMode = layoutMode
        super.init(frame: NSRect(x: 0, y: 0, width: ShelfAppearance.detailGridWidth, height: 260))
        setupUI()
        applyLayoutModeVisibility()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var mouseDownCanMoveWindow: Bool {
        false
    }

    // MARK: - Sizing

    /// Computes total panel size (including compact header + title bar chrome) for `itemCount`.
    public func preferredContentSize(for itemCount: Int) -> CGSize {
        let headerAndBottomChrome: CGFloat = 38.0 + 36.0 // Top compact header + bottom title pill
        let detailChrome: CGFloat = 28.0 + 28.0 + 16.0   // Toolbar + footer + internal margins
        let extraSearch: CGFloat = (itemCount > 8 || isSearchVisible) ? 30.0 : 0.0
        let extraRename: CGFloat = isInlineRenaming ? 32.0 : 0.0
        let chromeTotal = headerAndBottomChrome + detailChrome + extraSearch + extraRename

        switch layoutMode {
        case .grid:
            let rows = max(1, Int(ceil(Double(max(1, itemCount)) / 3.0)))
            let gridBody = CGFloat(rows) * 108.0 + CGFloat(max(0, rows - 1)) * 8.0 + 12.0
            let height = min(ShelfAppearance.detailMaxHeight, max(248.0, chromeTotal + gridBody))
            return CGSize(width: ShelfAppearance.detailGridWidth, height: height)

        case .list:
            let rows = max(1, itemCount)
            let listBody = CGFloat(rows) * 44.0 + CGFloat(max(0, rows - 1)) * 4.0 + 8.0
            let height = min(ShelfAppearance.detailMaxHeight, max(220.0, chromeTotal + listBody))
            return CGSize(width: ShelfAppearance.detailListWidth, height: height)
        }
    }

    // MARK: - Reload & Data

    public func reload(items: [ShelfItem]) {
        guard !isClosed else { return }
        allItems = items

        let validIDs = Set(items.map(\.id))
        selectedItemIDs.formIntersection(validIDs)
        if let anchor = selectionAnchorID, !validIDs.contains(anchor) {
            selectionAnchorID = nil
        }
        if let focus = selectionFocusID, !validIDs.contains(focus) {
            selectionFocusID = nil
        }

        // Prune metadata & cancel tasks for removed items
        for (id, task) in metadataTasks where !validIDs.contains(id) {
            task.cancel()
            metadataTasks.removeValue(forKey: id)
        }
        metadataByItemID = metadataByItemID.filter { validIDs.contains($0.key) }

        if items.count > 8 && !isSearchVisible {
            setSearchVisible(true)
        } else if items.count <= 8 && searchField.stringValue.isEmpty && isSearchVisible {
            setSearchVisible(false)
        }

        applyFilterAndReload()
        updateFooterAndSelectionSummary()
        scheduleMetadataInspectionForVisibleItems()
    }

    public func selectAll() {
        selectedItemIDs = Set(displayedItems.map(\.id))
        selectionAnchorID = displayedItems.first?.id
        selectionFocusID = displayedItems.last?.id
        reloadDisplayedContent()
        updateFooterAndSelectionSummary()
        onSelectionChanged?(selectedItemIDs)
    }

    public func clearSelection() {
        guard !selectedItemIDs.isEmpty else { return }
        selectedItemIDs.removeAll()
        selectionAnchorID = nil
        selectionFocusID = nil
        reloadDisplayedContent()
        updateFooterAndSelectionSummary()
        onSelectionChanged?(selectedItemIDs)
    }

    public func focusSearchField() {
        setSearchVisible(true)
        if !isHeadless {
            window?.makeFirstResponder(searchField)
        }
    }

    /// Returns items currently targeted by keyboard/menu actions (selected items if non-empty, else all items).
    public func activeTargetItems() -> [ShelfItem] {
        if selectedItemIDs.isEmpty {
            return allItems
        }
        return allItems.filter { selectedItemIDs.contains($0.id) }
    }

    public func selectedItemIndexForQuickLook() -> Int {
        // Map selected (or first visible filtered) item back to its index in `allItems`
        if let selectedItem = displayedItems.first(where: { selectedItemIDs.contains($0.id) }),
           let indexInAll = allItems.firstIndex(where: { $0.id == selectedItem.id }) {
            return indexInAll
        }
        if let firstDisplayed = displayedItems.first,
           let indexInAll = allItems.firstIndex(where: { $0.id == firstDisplayed.id }) {
            return indexInAll
        }
        return 0
    }

    // MARK: - Keyboard Arrow Navigation

    @discardableResult
    public func navigateSelection(keyCode: UInt16, extendSelection: Bool) -> Bool {
        guard !displayedItems.isEmpty else { return false }

        let currentIndex: Int
        if let focus = selectionFocusID, let idx = displayedItems.firstIndex(where: { $0.id == focus }) {
            currentIndex = idx
        } else if let anchor = selectionAnchorID, let idx = displayedItems.firstIndex(where: { $0.id == anchor }) {
            currentIndex = idx
        } else if let firstSelected = displayedItems.firstIndex(where: { selectedItemIDs.contains($0.id) }) {
            currentIndex = firstSelected
        } else {
            currentIndex = -1
        }

        let columns = layoutMode == .grid ? 3 : 1
        var nextIndex: Int

        switch keyCode {
        case 123: // Left
            nextIndex = currentIndex <= 0 ? 0 : currentIndex - 1
        case 124: // Right
            nextIndex = currentIndex < 0 ? 0 : min(displayedItems.count - 1, currentIndex + 1)
        case 125: // Down
            nextIndex = currentIndex < 0 ? 0 : min(displayedItems.count - 1, currentIndex + columns)
        case 126: // Up
            nextIndex = currentIndex < 0 ? 0 : max(0, currentIndex - columns)
        default:
            return false
        }

        let targetID = displayedItems[nextIndex].id
        if extendSelection {
            if selectionAnchorID == nil || !displayedItems.contains(where: { $0.id == selectionAnchorID }) {
                selectionAnchorID = displayedItems[max(0, currentIndex)].id
            }
            selectionFocusID = targetID
            if let anchor = selectionAnchorID,
               let anchorIdx = displayedItems.firstIndex(where: { $0.id == anchor }) {
                let low = min(anchorIdx, nextIndex)
                let high = max(anchorIdx, nextIndex)
                selectedItemIDs = Set(displayedItems[low...high].map(\.id))
            } else {
                selectedItemIDs = [targetID]
            }
        } else {
            selectedItemIDs = [targetID]
            selectionAnchorID = targetID
            selectionFocusID = targetID
        }

        reloadDisplayedContent()
        scrollItemVisible(at: nextIndex)
        updateFooterAndSelectionSummary()
        onSelectionChanged?(selectedItemIDs)
        return true
    }

    // MARK: - Selection Helpers (Cmd+Click / Shift+Click)

    public func handleItemSelection(itemID: ShelfItemID, modifiers: NSEvent.ModifierFlags) {
        guard let clickedIndex = displayedItems.firstIndex(where: { $0.id == itemID }) else { return }

        if modifiers.contains(.command) {
            if selectedItemIDs.contains(itemID) {
                selectedItemIDs.remove(itemID)
            } else {
                selectedItemIDs.insert(itemID)
                selectionAnchorID = itemID
                selectionFocusID = itemID
            }
        } else if modifiers.contains(.shift),
                  let anchor = selectionAnchorID,
                  let anchorIndex = displayedItems.firstIndex(where: { $0.id == anchor }) {
            let low = min(anchorIndex, clickedIndex)
            let high = max(anchorIndex, clickedIndex)
            selectedItemIDs = Set(displayedItems[low...high].map(\.id))
            selectionFocusID = itemID
        } else {
            selectedItemIDs = [itemID]
            selectionAnchorID = itemID
            selectionFocusID = itemID
        }

        reloadDisplayedContent()
        updateFooterAndSelectionSummary()
        onSelectionChanged?(selectedItemIDs)
    }

    // MARK: - Opening Items (P2-02 Safe URL Scheme Allowlist + P0-14 Headless Gate)

    public func openItems(ids: [ShelfItemID]) {
        let targets = ids.compactMap { id in allItems.first(where: { $0.id == id }) }
        guard !targets.isEmpty else { return }

        var openableURLs: [URL] = []
        for item in targets {
            switch item.payload {
            case .file(let filePayload):
                if ShelfStore.fileEntryExists(atPath: filePayload.url.path) {
                    openableURLs.append(filePayload.url)
                } else {
                    onErrorMessage?("Missing file: \(filePayload.displayName)")
                }
            case .url(let urlPayload):
                if let scheme = urlPayload.url.scheme?.lowercased(),
                   Self.allowedOpenURLSchemes.contains(scheme) {
                    openableURLs.append(urlPayload.url)
                } else {
                    onErrorMessage?("Blocked opening unsupported URL scheme.")
                }
            case .text, .image:
                onQuickLook?([item.id])
            }
        }

        guard !openableURLs.isEmpty else { return }
        lastOpenedURLsForTesting = openableURLs

        guard !isHeadless else { return }
        for url in openableURLs {
            NSWorkspace.shared.open(url)
        }
    }

    public func openSelectedItems() {
        let ids = selectedItemIDs.isEmpty
            ? (displayedItems.first.map { [$0.id] } ?? [])
            : displayedItems.map(\.id).filter { selectedItemIDs.contains($0) }
        openItems(ids: ids)
    }

    // MARK: - Inline File Rename

    public func beginInlineRenameSelectedItem() {
        let selectedFiles = displayedItems.filter { item in
            guard selectedItemIDs.contains(item.id) else { return false }
            if case .file = item.payload { return true }
            return false
        }
        guard selectedFiles.count == 1, let target = selectedFiles.first else { return }
        beginInlineRename(itemID: target.id)
    }

    public func beginInlineRename(itemID: ShelfItemID) {
        guard let item = allItems.first(where: { $0.id == itemID }),
              case .file(let filePayload) = item.payload else {
            return
        }

        renamingItemID = itemID
        renamingOriginalURL = filePayload.url
        isInlineRenaming = true
        renameContainer.isHidden = false
        renameHeightConstraint.constant = 28

        let currentName = filePayload.url.lastPathComponent
        renameField.stringValue = currentName

        if !isHeadless, let window {
            window.makeFirstResponder(renameField)
            // Pre-select basename ONLY so extension is preserved cleanly
            if let editor = window.fieldEditor(false, for: renameField) as? NSTextView {
                let nsName = currentName as NSString
                let ext = nsName.pathExtension
                let baseLen = (!filePayload.isDirectory && !ext.isEmpty)
                    ? max(0, nsName.length - ext.count - 1)
                    : nsName.length
                editor.selectedRange = NSRange(location: 0, length: baseLen)
            }
        }
    }

    public func cancelInlineRename() {
        renamingItemID = nil
        renamingOriginalURL = nil
        isInlineRenaming = false
        renameContainer.isHidden = true
        renameHeightConstraint.constant = 0
        if !isHeadless {
            window?.makeFirstResponder(nil)
        }
    }

    public func commitInlineRename(proposedName: String? = nil) {
        guard let itemID = renamingItemID, let oldURL = renamingOriginalURL else {
            cancelInlineRename()
            return
        }
        let rawName = (proposedName ?? renameField.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        cancelInlineRename()

        guard !rawName.isEmpty, rawName != oldURL.lastPathComponent else {
            return
        }
        let sanitized = PasteboardCodec.sanitizeFileName(rawName, defaultBase: "Renamed")
        let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(sanitized, isDirectory: oldURL.hasDirectoryPath)
        let row = BatchRenamePreviewRow(itemID: itemID, originalURL: oldURL, proposedURL: newURL, hasConflict: false)

        renameTask?.cancel()
        renameTask = Task { @MainActor [weak self] in
            guard let self, !self.isClosed else { return }
            do {
                let results = try await BatchRenameAction.execute(plan: [row])
                guard !self.isClosed, let renamed = results.first else { return }
                self.onFileRenamed?(renamed.itemID, renamed.newURL)
                self.onStatusToast?("Renamed to \(renamed.newURL.lastPathComponent)")
            } catch {
                guard !self.isClosed else { return }
                self.onErrorMessage?(error.localizedDescription)
            }
        }
    }

    // MARK: - Teardown (P0-12 & P1-09 Zero Leak Guarantee)

    public func prepareForClose() {
        isClosed = true
        for (_, task) in metadataTasks {
            task.cancel()
        }
        metadataTasks.removeAll()
        renameTask?.cancel()
        renameTask = nil

        for item in collectionView.visibleItems() {
            (item as? ShelfDetailGridItem)?.cancelPendingThumbnail()
        }
        tableView.enumerateAvailableRowViews { rowView, _ in
            for sub in rowView.subviews {
                (sub as? ShelfItemRowView)?.prepareForClose()
            }
        }

        collectionView.dataSource = nil
        collectionView.delegate = nil
        tableView.dataSource = nil
        tableView.delegate = nil
        searchField.delegate = nil
        renameField.delegate = nil

        onBeginDrag = nil
        onRemoveItems = nil
        onClearAll = nil
        onQuickLook = nil
        onOpenCommandBar = nil
        onMoveToTrash = nil
        onOpenWithApp = nil
        onFileRenamed = nil
        onSelectionChanged = nil
        onLayoutModeChanged = nil
        onErrorMessage = nil
        onStatusToast = nil
    }

    // MARK: - NSCollectionViewDataSource & Delegate (Virtualized Grid)

    public func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        displayedItems.count
    }

    public func collectionView(
        _ collectionView: NSCollectionView,
        itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let cvItem = collectionView.makeItem(withIdentifier: Self.gridItemIdentifier, for: indexPath)
        guard let gridItem = cvItem as? ShelfDetailGridItem,
              indexPath.item >= 0 && indexPath.item < displayedItems.count else {
            return cvItem
        }

        let item = displayedItems[indexPath.item]
        let isSelected = selectedItemIDs.contains(item.id)
        let meta = showItemMetadata ? metadataByItemID[item.id]?.formattedSummary : nil
        requestMetadataIfNeeded(for: item)

        gridItem.configure(
            item: item,
            isSelected: isSelected,
            metadataText: meta,
            shelfColor: shelfColor,
            onSelect: { [weak self] itemID, modifiers in
                self?.handleItemSelection(itemID: itemID, modifiers: modifiers)
            },
            onDoubleClick: { [weak self] itemID in
                self?.openItems(ids: [itemID])
            },
            onBeginDrag: { [weak self] itemID, event in
                self?.beginDrag(startingFrom: itemID, event: event)
            },
            onRemove: { [weak self] itemID in
                self?.onRemoveItems?([itemID])
            },
            onQuickLook: { [weak self] itemID in
                self?.onQuickLook?([itemID])
            },
            onRename: { [weak self] itemID in
                self?.beginInlineRename(itemID: itemID)
            },
            onMoveToTrash: { [weak self] itemID in
                self?.onMoveToTrash?([itemID])
            },
            onOpenWith: { [weak self] itemID, appURL in
                self?.onOpenWithApp?([itemID], appURL)
            }
        )
        return gridItem
    }

    // MARK: - NSTableViewDataSource & Delegate (Virtualized List)

    public func numberOfRows(in tableView: NSTableView) -> Int {
        displayedItems.count
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        44.0
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < displayedItems.count else { return nil }
        let item = displayedItems[row]
        let isSelected = selectedItemIDs.contains(item.id)
        let meta = showItemMetadata ? metadataByItemID[item.id]?.formattedSummary : nil
        requestMetadataIfNeeded(for: item)

        let rowView: ShelfItemRowView
        if let reused = tableView.makeView(withIdentifier: Self.listRowIdentifier, owner: self) as? ShelfItemRowView {
            rowView = reused
            rowView.configure(
                item: item,
                isSelected: isSelected,
                metadataText: meta,
                shelfColor: shelfColor,
                onRemove: { [weak self] id in self?.onRemoveItems?([id]) },
                onBeginDrag: { [weak self] id, event in self?.beginDrag(startingFrom: id, event: event) },
                onSelect: { [weak self] id, mods in self?.handleItemSelection(itemID: id, modifiers: mods) },
                onDoubleClick: { [weak self] id in self?.openItems(ids: [id]) },
                onQuickLook: { [weak self] id in self?.onQuickLook?([id]) },
                onRename: { [weak self] id in self?.beginInlineRename(itemID: id) },
                onMoveToTrash: { [weak self] id in self?.onMoveToTrash?([id]) },
                onOpenWith: { [weak self] id, appURL in self?.onOpenWithApp?([id], appURL) }
            )
        } else {
            rowView = ShelfItemRowView(
                item: item,
                onRemove: { [weak self] id in self?.onRemoveItems?([id]) },
                onBeginDrag: { [weak self] id, event in self?.beginDrag(startingFrom: id, event: event) },
                isSelected: isSelected,
                metadataText: meta,
                onSelect: { [weak self] id, mods in self?.handleItemSelection(itemID: id, modifiers: mods) },
                onDoubleClick: { [weak self] id in self?.openItems(ids: [id]) },
                onQuickLook: { [weak self] id in self?.onQuickLook?([id]) },
                onRename: { [weak self] id in self?.beginInlineRename(itemID: id) },
                onMoveToTrash: { [weak self] id in self?.onMoveToTrash?([id]) },
                onOpenWith: { [weak self] id, appURL in self?.onOpenWithApp?([id], appURL) }
            )
            rowView.identifier = Self.listRowIdentifier
        }
        return rowView
    }

    // MARK: - Search & Inline Rename Delegates

    public func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSSearchField, field === searchField {
            applyFilterAndReload()
            updateFooterAndSelectionSummary()
        }
    }

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if control === renameField {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                commitInlineRename()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                cancelInlineRename()
                return true
            }
        } else if control === searchField {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                searchField.stringValue = ""
                applyFilterAndReload()
                if allItems.count <= 8 {
                    setSearchVisible(false)
                }
                window?.makeFirstResponder(nil)
                return true
            }
        }
        return false
    }

    // MARK: - Appearance

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicColors()
    }

    // MARK: - Private Implementation

    private func beginDrag(startingFrom itemID: ShelfItemID, event: NSEvent) {
        let draggedIDs: [ShelfItemID]
        if selectedItemIDs.contains(itemID) && selectedItemIDs.count > 1 {
            // Preserve exact shelf display order when dragging a multi-selection
            draggedIDs = displayedItems.map(\.id).filter { selectedItemIDs.contains($0) }
        } else {
            draggedIDs = [itemID]
        }
        onBeginDrag?(draggedIDs, event)
    }

    private func applyFilterAndReload() {
        let query = searchField.stringValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)

        if query.isEmpty {
            displayedItems = allItems
        } else {
            displayedItems = allItems.filter { item in
                let titleMatch = item.title
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    .contains(query)
                if titleMatch { return true }
                let subtitleMatch = item.subtitle
                    .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                    .contains(query)
                if subtitleMatch { return true }
                if let ext = item.fileExtension, ext.lowercased().contains(query) {
                    return true
                }
                return false
            }
        }

        emptyFilterLabel.isHidden = !displayedItems.isEmpty
        reloadDisplayedContent()
    }

    private func reloadDisplayedContent() {
        switch layoutMode {
        case .grid:
            collectionView.reloadData()
        case .list:
            tableView.reloadData()
            if !displayedItems.isEmpty, listScrollView.bounds.height > 0 {
                let clipView = listScrollView.contentView
                if clipView.bounds.origin.y < 0 || selectedItemIDs.isEmpty {
                    clipView.scroll(to: .zero)
                    listScrollView.reflectScrolledClipView(clipView)
                }
            }
        }
    }

    private func applyLayoutModeVisibility() {
        let isGrid = layoutMode == .grid
        gridScrollView.isHidden = !isGrid
        listScrollView.isHidden = isGrid
    }

    private func setSearchVisible(_ visible: Bool) {
        guard isSearchVisible != visible else { return }
        isSearchVisible = visible
        searchContainer.isHidden = !visible
        searchHeightConstraint.constant = visible ? 26 : 0
    }

    private func scrollItemVisible(at index: Int) {
        guard index >= 0 && index < displayedItems.count else { return }
        guard bounds.height > 0 else { return }
        switch layoutMode {
        case .grid:
            guard gridScrollView.bounds.height > 0 else { return }
            let indexPath = IndexPath(item: index, section: 0)
            collectionView.scrollToItems(at: [indexPath], scrollPosition: .nearestHorizontalEdge)
        case .list:
            guard listScrollView.bounds.height > 0 else { return }
            tableView.scrollRowToVisible(index)
        }
    }

    private func scheduleMetadataInspectionForVisibleItems() {
        guard showItemMetadata else { return }
        // Inspect up to first 24 items immediately; remaining items inspect lazily as cells appear (P0-12)
        for item in displayedItems.prefix(24) {
            requestMetadataIfNeeded(for: item)
        }
    }

    private func requestMetadataIfNeeded(for item: ShelfItem) {
        guard !isClosed, showItemMetadata else { return }
        guard metadataByItemID[item.id] == nil, metadataTasks[item.id] == nil else { return }

        let targetItem = item
        metadataTasks[item.id] = Task { @MainActor [weak self] in
            let metadata = await FileMetadataInspector.inspect(item: targetItem)
            guard let self, !self.isClosed, !Task.isCancelled else { return }
            self.metadataTasks.removeValue(forKey: targetItem.id)
            self.metadataByItemID[targetItem.id] = metadata
            self.applyMetadataUpdate(for: targetItem.id, metadata: metadata)
        }
    }

    private func applyMetadataUpdate(for itemID: ShelfItemID, metadata: FileMetadata) {
        guard let rowIndex = displayedItems.firstIndex(where: { $0.id == itemID }) else { return }
        switch layoutMode {
        case .list:
            if let rowView = tableView.view(atColumn: 0, row: rowIndex, makeIfNecessary: false) as? ShelfItemRowView {
                rowView.updateMetadataText(metadata.formattedSummary)
            }
        case .grid:
            let path = IndexPath(item: rowIndex, section: 0)
            if let gridItem = collectionView.item(at: path) as? ShelfDetailGridItem {
                gridItem.updateMetadataText(metadata.formattedSummary)
            }
        }
    }

    private func updateFooterAndSelectionSummary() {
        let count = allItems.count
        let itemWord = count == 1 ? "item" : "items"
        let totalBytes = allItems.reduce(into: Int64(0)) { acc, item in
            if case .file(let f) = item.payload, let b = f.fileSizeBytes {
                acc += b
            }
        }
        if totalBytes > 0 {
            let formatted = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            footerSummaryLabel.stringValue = "\(count) \(itemWord) · \(formatted)"
        } else {
            footerSummaryLabel.stringValue = "\(count) \(itemWord)"
        }

        if selectedItemIDs.isEmpty {
            selectionInfoLabel.stringValue = displayedItems.count == count
                ? ""
                : "\(displayedItems.count) of \(count)"
        } else {
            selectionInfoLabel.stringValue = "\(selectedItemIDs.count) selected"
        }

        clearButton.isEnabled = !allItems.isEmpty
        actionsButton.isEnabled = !allItems.isEmpty
    }

    @objc private func handleLayoutSegmentChanged() {
        layoutMode = layoutSegmentedControl.selectedSegment == 0 ? .grid : .list
    }

    @objc private func handleToggleSearch() {
        if isSearchVisible {
            searchField.stringValue = ""
            applyFilterAndReload()
            setSearchVisible(false)
        } else {
            focusSearchField()
        }
    }

    @objc private func handleClearClicked() {
        let keepOpen = NSEvent.modifierFlags.contains(.option)
        onClearAll?(keepOpen)
    }

    @objc private func handleActionsClicked() {
        onOpenCommandBar?()
    }

    private func applyDynamicColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = ShelfAppearance.isDarkAppearance(effectiveAppearance)
            footerDivider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.28).cgColor

            let actionColor: NSColor = isDark
                ? NSColor(srgbRed: 0.45, green: 0.78, blue: 1.0, alpha: 1.0)
                : .controlAccentColor
            actionsButton.contentTintColor = actionColor
            actionsButton.attributedTitle = NSAttributedString(
                string: "Actions ⌘K",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: actionColor
                ]
            )
        }
    }

    private func setupUI() {
        wantsLayer = true

        // 1. Toolbar row
        toolbarRow.translatesAutoresizingMaskIntoConstraints = false

        layoutSegmentedControl.translatesAutoresizingMaskIntoConstraints = false
        layoutSegmentedControl.segmentCount = 2
        layoutSegmentedControl.segmentStyle = .texturedRounded
        layoutSegmentedControl.trackingMode = .selectOne
        layoutSegmentedControl.controlSize = .small
        layoutSegmentedControl.setImage(
            NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "Grid View"),
            forSegment: 0
        )
        layoutSegmentedControl.setImage(
            NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "List View"),
            forSegment: 1
        )
        layoutSegmentedControl.setWidth(28, forSegment: 0)
        layoutSegmentedControl.setWidth(28, forSegment: 1)
        layoutSegmentedControl.selectedSegment = layoutMode == .grid ? 0 : 1
        layoutSegmentedControl.target = self
        layoutSegmentedControl.action = #selector(handleLayoutSegmentChanged)
        layoutSegmentedControl.toolTip = "Switch between Grid and List layout"
        layoutSegmentedControl.setAccessibilityLabel("Detail view layout")

        selectionInfoLabel.font = ShelfAppearance.detailMetadataFont
        selectionInfoLabel.textColor = .secondaryLabelColor
        selectionInfoLabel.alignment = .center
        selectionInfoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        searchToggleButton.translatesAutoresizingMaskIntoConstraints = false
        searchToggleButton.bezelStyle = .inline
        searchToggleButton.isBordered = false
        searchToggleButton.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Filter items")
        searchToggleButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        searchToggleButton.contentTintColor = .secondaryLabelColor
        searchToggleButton.toolTip = "Filter items (⌘F)"
        searchToggleButton.setAccessibilityLabel("Filter shelf items")
        searchToggleButton.target = self
        searchToggleButton.action = #selector(handleToggleSearch)

        toolbarRow.addSubview(layoutSegmentedControl)
        toolbarRow.addSubview(selectionInfoLabel)
        toolbarRow.addSubview(searchToggleButton)

        // 2. Search row (collapsible)
        searchContainer.translatesAutoresizingMaskIntoConstraints = false
        searchContainer.isHidden = true
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.controlSize = .small
        searchField.bezelStyle = .roundedBezel
        searchField.focusRingType = .none
        searchField.font = NSFont.systemFont(ofSize: 11.5)
        searchField.placeholderString = "Filter items…"
        searchField.delegate = self
        searchField.setAccessibilityLabel("Filter shelf items")
        searchContainer.addSubview(searchField)

        // 3. Inline rename row (collapsible)
        renameContainer.translatesAutoresizingMaskIntoConstraints = false
        renameContainer.isHidden = true
        renameLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        renameLabel.textColor = .secondaryLabelColor
        renameLabel.setContentHuggingPriority(.required, for: .horizontal)

        renameField.translatesAutoresizingMaskIntoConstraints = false
        renameField.controlSize = .small
        renameField.font = NSFont.systemFont(ofSize: 11.5)
        renameField.isBezeled = true
        renameField.bezelStyle = .roundedBezel
        renameField.delegate = self
        renameField.setAccessibilityLabel("Rename file")

        renameContainer.addSubview(renameLabel)
        renameContainer.addSubview(renameField)

        // 4. Virtualized Grid (NSCollectionView)
        gridLayout.itemSize = NSSize(width: 94, height: 108)
        gridLayout.minimumInteritemSpacing = 8
        gridLayout.minimumLineSpacing = 8
        gridLayout.sectionInset = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)

        collectionView.collectionViewLayout = gridLayout
        collectionView.backgroundColors = [.clear]
        collectionView.isSelectable = false // Custom Cmd/Shift selection handled cleanly per tile
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ShelfDetailGridItem.self, forItemWithIdentifier: Self.gridItemIdentifier)

        gridScrollView.translatesAutoresizingMaskIntoConstraints = false
        gridScrollView.drawsBackground = false
        gridScrollView.borderType = .noBorder
        gridScrollView.scrollerStyle = .overlay
        gridScrollView.hasVerticalScroller = true
        gridScrollView.autohidesScrollers = true
        gridScrollView.documentView = collectionView

        // 5. Virtualized List (NSTableView)
        let listColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("DetailListColumn"))
        listColumn.resizingMask = .autoresizingMask
        tableView.addTableColumn(listColumn)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: 4)
        tableView.rowHeight = 44
        tableView.dataSource = self
        tableView.delegate = self

        listScrollView.translatesAutoresizingMaskIntoConstraints = false
        listScrollView.drawsBackground = false
        listScrollView.borderType = .noBorder
        listScrollView.scrollerStyle = .overlay
        listScrollView.hasVerticalScroller = true
        listScrollView.autohidesScrollers = true
        listScrollView.documentView = tableView

        // Empty filter label
        emptyFilterLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyFilterLabel.textColor = .secondaryLabelColor
        emptyFilterLabel.alignment = .center
        emptyFilterLabel.isHidden = true

        // 6. Footer bar
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        footerDivider.wantsLayer = true

        footerRow.translatesAutoresizingMaskIntoConstraints = false
        footerSummaryLabel.font = ShelfAppearance.detailMetadataFont
        footerSummaryLabel.textColor = .secondaryLabelColor
        footerSummaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        clearButton.translatesAutoresizingMaskIntoConstraints = false
        clearButton.bezelStyle = .inline
        clearButton.isBordered = false
        clearButton.title = "Clear"
        clearButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        clearButton.contentTintColor = .secondaryLabelColor
        clearButton.toolTip = "Clear items (hold Option to keep shelf open)"
        clearButton.setAccessibilityLabel("Clear all items")
        clearButton.target = self
        clearButton.action = #selector(handleClearClicked)

        actionsButton.translatesAutoresizingMaskIntoConstraints = false
        actionsButton.bezelStyle = .inline
        actionsButton.isBordered = false
        actionsButton.title = "Actions ⌘K"
        actionsButton.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        actionsButton.contentTintColor = .controlAccentColor
        actionsButton.toolTip = "Open Command Bar (⌘K)"
        actionsButton.setAccessibilityLabel("Open Quick Actions Command Bar")
        actionsButton.target = self
        actionsButton.action = #selector(handleActionsClicked)

        footerRow.addSubview(footerSummaryLabel)
        footerRow.addSubview(clearButton)
        footerRow.addSubview(actionsButton)

        addSubview(toolbarRow)
        addSubview(searchContainer)
        addSubview(renameContainer)
        addSubview(gridScrollView)
        addSubview(listScrollView)
        addSubview(emptyFilterLabel)
        addSubview(footerDivider)
        addSubview(footerRow)

        searchHeightConstraint = searchContainer.heightAnchor.constraint(equalToConstant: 0)
        renameHeightConstraint = renameContainer.heightAnchor.constraint(equalToConstant: 0)

        NSLayoutConstraint.activate([
            toolbarRow.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            toolbarRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            toolbarRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            toolbarRow.heightAnchor.constraint(equalToConstant: 24),

            layoutSegmentedControl.leadingAnchor.constraint(equalTo: toolbarRow.leadingAnchor),
            layoutSegmentedControl.centerYAnchor.constraint(equalTo: toolbarRow.centerYAnchor),

            searchToggleButton.trailingAnchor.constraint(equalTo: toolbarRow.trailingAnchor),
            searchToggleButton.centerYAnchor.constraint(equalTo: toolbarRow.centerYAnchor),
            searchToggleButton.widthAnchor.constraint(equalToConstant: 22),
            searchToggleButton.heightAnchor.constraint(equalToConstant: 22),

            selectionInfoLabel.leadingAnchor.constraint(greaterThanOrEqualTo: layoutSegmentedControl.trailingAnchor, constant: 6),
            selectionInfoLabel.trailingAnchor.constraint(lessThanOrEqualTo: searchToggleButton.leadingAnchor, constant: -6),
            selectionInfoLabel.centerXAnchor.constraint(equalTo: toolbarRow.centerXAnchor),
            selectionInfoLabel.centerYAnchor.constraint(equalTo: toolbarRow.centerYAnchor),

            searchContainer.topAnchor.constraint(equalTo: toolbarRow.bottomAnchor, constant: 4),
            searchContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            searchContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            searchHeightConstraint,

            searchField.leadingAnchor.constraint(equalTo: searchContainer.leadingAnchor),
            searchField.trailingAnchor.constraint(equalTo: searchContainer.trailingAnchor),
            searchField.centerYAnchor.constraint(equalTo: searchContainer.centerYAnchor),

            renameContainer.topAnchor.constraint(equalTo: searchContainer.bottomAnchor, constant: 2),
            renameContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            renameContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            renameHeightConstraint,

            renameLabel.leadingAnchor.constraint(equalTo: renameContainer.leadingAnchor),
            renameLabel.centerYAnchor.constraint(equalTo: renameContainer.centerYAnchor),

            renameField.leadingAnchor.constraint(equalTo: renameLabel.trailingAnchor, constant: 6),
            renameField.trailingAnchor.constraint(equalTo: renameContainer.trailingAnchor),
            renameField.centerYAnchor.constraint(equalTo: renameContainer.centerYAnchor),

            gridScrollView.topAnchor.constraint(equalTo: renameContainer.bottomAnchor, constant: 4),
            gridScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            gridScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            gridScrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -2),

            listScrollView.topAnchor.constraint(equalTo: renameContainer.bottomAnchor, constant: 4),
            listScrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            listScrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            listScrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -2),

            emptyFilterLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyFilterLabel.centerYAnchor.constraint(equalTo: gridScrollView.centerYAnchor),

            footerDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            footerDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            footerDivider.bottomAnchor.constraint(equalTo: footerRow.topAnchor, constant: -2),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footerRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            footerRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            footerRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            footerRow.heightAnchor.constraint(equalToConstant: 24),

            footerSummaryLabel.leadingAnchor.constraint(equalTo: footerRow.leadingAnchor),
            footerSummaryLabel.centerYAnchor.constraint(equalTo: footerRow.centerYAnchor),
            footerSummaryLabel.trailingAnchor.constraint(lessThanOrEqualTo: clearButton.leadingAnchor, constant: -8),

            actionsButton.trailingAnchor.constraint(equalTo: footerRow.trailingAnchor),
            actionsButton.centerYAnchor.constraint(equalTo: footerRow.centerYAnchor),

            clearButton.trailingAnchor.constraint(equalTo: actionsButton.leadingAnchor, constant: -10),
            clearButton.centerYAnchor.constraint(equalTo: footerRow.centerYAnchor)
        ])

        applyDynamicColors()
    }
}

// MARK: - Non-Movable Segmented Control (P0-05)

@MainActor
private final class NonMovableSegmentedControl: NSSegmentedControl {
    override var mouseDownCanMoveWindow: Bool { false }
}

// MARK: - Virtualized Grid Cell (88×104 pt)

@MainActor
private final class ShelfDetailGridItem: NSCollectionViewItem {
    private let tileView = ShelfDetailGridTileView()

    override func loadView() {
        self.view = tileView
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        tileView.cancelPendingThumbnail()
    }

    func configure(
        item: ShelfItem,
        isSelected: Bool,
        metadataText: String?,
        shelfColor: ShelfColor,
        onSelect: @escaping @MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void,
        onDoubleClick: @escaping @MainActor (ShelfItemID) -> Void,
        onBeginDrag: @escaping @MainActor (ShelfItemID, NSEvent) -> Void,
        onRemove: @escaping @MainActor (ShelfItemID) -> Void,
        onQuickLook: @escaping @MainActor (ShelfItemID) -> Void,
        onRename: @escaping @MainActor (ShelfItemID) -> Void,
        onMoveToTrash: @escaping @MainActor (ShelfItemID) -> Void,
        onOpenWith: @escaping @MainActor (ShelfItemID, URL) -> Void
    ) {
        tileView.configure(
            item: item,
            isSelected: isSelected,
            metadataText: metadataText,
            shelfColor: shelfColor,
            onSelect: onSelect,
            onDoubleClick: onDoubleClick,
            onBeginDrag: onBeginDrag,
            onRemove: onRemove,
            onQuickLook: onQuickLook,
            onRename: onRename,
            onMoveToTrash: onMoveToTrash,
            onOpenWith: onOpenWith
        )
    }

    func updateMetadataText(_ text: String?) {
        tileView.updateMetadataText(text)
    }

    func cancelPendingThumbnail() {
        tileView.cancelPendingThumbnail()
    }
}

@MainActor
private final class ShelfDetailGridTileView: NSView {
    private var item: ShelfItem?
    private var isSelectedTile: Bool = false
    private var shelfColor: ShelfColor = .neutral
    private var isHovered: Bool = false

    private var onSelect: (@MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void)?
    private var onDoubleClick: (@MainActor (ShelfItemID) -> Void)?
    private var onBeginDrag: (@MainActor (ShelfItemID, NSEvent) -> Void)?
    private var onRemove: (@MainActor (ShelfItemID) -> Void)?
    private var onQuickLook: (@MainActor (ShelfItemID) -> Void)?
    private var onRename: (@MainActor (ShelfItemID) -> Void)?
    private var onMoveToTrash: (@MainActor (ShelfItemID) -> Void)?
    private var onOpenWith: (@MainActor (ShelfItemID, URL) -> Void)?

    private let thumbStage = NonHitTestingView()
    private let thumbContainer = NonHitTestingView()
    private let thumbClipView = NonHitTestingView()
    private let thumbImageView = PassThroughImageView(frame: .zero)
    private let titleLabel = PassThroughTextField.makeLabel("")
    private let metaLabel = PassThroughTextField.makeLabel("")
    private let removeButton = NonMovableControlButton(frame: .zero)

    private var thumbWidthConstraint: NSLayoutConstraint!
    private var thumbHeightConstraint: NSLayoutConstraint!
    private var usesPhotoFrame: Bool = false

    private var thumbnailToken: UUID?
    private var mouseDownPoint: NSPoint?
    private var didStartDrag = false
    private var trackingAreaRef: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 94, height: 108))
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        item: ShelfItem,
        isSelected: Bool,
        metadataText: String?,
        shelfColor: ShelfColor,
        onSelect: @escaping @MainActor (ShelfItemID, NSEvent.ModifierFlags) -> Void,
        onDoubleClick: @escaping @MainActor (ShelfItemID) -> Void,
        onBeginDrag: @escaping @MainActor (ShelfItemID, NSEvent) -> Void,
        onRemove: @escaping @MainActor (ShelfItemID) -> Void,
        onQuickLook: @escaping @MainActor (ShelfItemID) -> Void,
        onRename: @escaping @MainActor (ShelfItemID) -> Void,
        onMoveToTrash: @escaping @MainActor (ShelfItemID) -> Void,
        onOpenWith: @escaping @MainActor (ShelfItemID, URL) -> Void
    ) {
        let changed = self.item?.id != item.id || self.item?.contentKey != item.contentKey
        self.item = item
        self.isSelectedTile = isSelected
        self.shelfColor = shelfColor
        self.onSelect = onSelect
        self.onDoubleClick = onDoubleClick
        self.onBeginDrag = onBeginDrag
        self.onRemove = onRemove
        self.onQuickLook = onQuickLook
        self.onRename = onRename
        self.onMoveToTrash = onMoveToTrash
        self.onOpenWith = onOpenWith

        titleLabel.stringValue = item.title
        switch item.payload {
        case .file, .image:
            titleLabel.lineBreakMode = .byTruncatingMiddle
        case .text, .url:
            titleLabel.lineBreakMode = .byTruncatingTail
        }

        updateMetadataText(metadataText)
        removeButton.setAccessibilityLabel("Remove \(item.title)")
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.title)

        usesPhotoFrame = item.isImageFile || item.isPDFFile
        thumbContainer.layer?.borderWidth = usesPhotoFrame ? 1.5 : 0.0

        if changed || thumbImageView.image == nil {
            cancelPendingThumbnail()
            // Immediate preview (synchronous in headless visual QA; async in live scrolling)
            if HeadlessRuntime.isHeadless() {
                let preview = ThumbnailCache.shared.synchronousPreview(
                    for: item,
                    size: CGSize(width: 58, height: 58),
                    scale: 2.0
                )
                applyThumbnailImage(preview, tint: nil)
            } else {
                let placeholder = NSImage(
                    systemSymbolName: ShelfAppearance.symbolName(for: item),
                    accessibilityDescription: item.title
                )
                applyThumbnailImage(placeholder, tint: ShelfAppearance.accentColor(for: item.kind))
                let expectedID = item.id
                thumbnailToken = ThumbnailCache.shared.requestThumbnail(
                    for: item,
                    size: CGSize(width: 58, height: 58),
                    scale: 2.0
                ) { [weak self] image in
                    guard let self, self.item?.id == expectedID else { return }
                    self.applyThumbnailImage(image, tint: nil)
                }
            }
        } else {
            updateThumbnailFrameSize(for: thumbImageView.image)
        }

        applyDynamicColors()
    }

    private func applyThumbnailImage(_ image: NSImage?, tint: NSColor?) {
        thumbImageView.image = image
        thumbImageView.contentTintColor = tint
        updateThumbnailFrameSize(for: image)
    }

    /// Dynamically hugs the aspect-fit image/PDF rect inside the 58×58 stage (min side >= 30pt)
    /// so photo/PDF borders never show hollow letterbox gaps around landscape/portrait media.
    private func updateThumbnailFrameSize(for image: NSImage?) {
        let maxSide: CGFloat = 58.0
        let minSide: CGFloat = 30.0
        guard usesPhotoFrame,
              let image,
              image.size.width > 0,
              image.size.height > 0 else {
            thumbWidthConstraint.constant = maxSide
            thumbHeightConstraint.constant = maxSide
            return
        }

        let insetAllowance: CGFloat = 3.0 // 1.5pt border on each side
        let innerMax = maxSide - insetAllowance
        let scale = min(innerMax / image.size.width, innerMax / image.size.height)
        let fittedW = min(maxSide, max(minSide, (image.size.width * scale).rounded() + insetAllowance))
        let fittedH = min(maxSide, max(minSide, (image.size.height * scale).rounded() + insetAllowance))
        thumbWidthConstraint.constant = fittedW
        thumbHeightConstraint.constant = fittedH
    }

    func updateMetadataText(_ text: String?) {
        guard let item else { return }
        switch item.availability {
        case .available:
            metaLabel.stringValue = text ?? item.subtitle
            metaLabel.textColor = .secondaryLabelColor
        case .missing:
            metaLabel.stringValue = "Missing"
            metaLabel.textColor = .systemRed
        }
    }

    func cancelPendingThumbnail() {
        if let token = thumbnailToken {
            ThumbnailCache.shared.cancelRequest(token)
            thumbnailToken = nil
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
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

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyDynamicColors()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        removeButton.isHidden = false
        applyDynamicColors()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        removeButton.isHidden = true
        applyDynamicColors()
    }

    override func mouseDown(with event: NSEvent) {
        guard let item else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        if !removeButton.isHidden && removeButton.frame.contains(localPoint) {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            mouseDownPoint = nil
            didStartDrag = false
            onDoubleClick?(item.id)
            return
        }
        mouseDownPoint = localPoint
        didStartDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let item, !didStartDrag, let start = mouseDownPoint else { return }
        let pt = convert(event.locationInWindow, from: nil)
        if hypot(pt.x - start.x, pt.y - start.y) >= 4.0 {
            didStartDrag = true
            onBeginDrag?(item.id, event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let shouldSelect = !didStartDrag && mouseDownPoint != nil && bounds.contains(localPoint)
        mouseDownPoint = nil
        didStartDrag = false
        if shouldSelect, let item {
            onSelect?(item.id, event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        }
        super.mouseUp(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item else { return nil }
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open", action: #selector(handleOpen), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        if case .file(let filePayload) = item.payload,
           ShelfStore.fileEntryExists(atPath: filePayload.url.path) {
            let apps = OpenWithResolver.commonApplications(for: [filePayload.url])
            if !apps.isEmpty {
                let openWithItem = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for app in apps {
                    let appItem = NSMenuItem(
                        title: app.isDefault ? "\(app.displayName) (Default)" : app.displayName,
                        action: #selector(handleOpenWith(_:)),
                        keyEquivalent: ""
                    )
                    appItem.target = self
                    appItem.representedObject = app.bundleURL
                    sub.addItem(appItem)
                }
                openWithItem.submenu = sub
                menu.addItem(openWithItem)
            }
        }

        let qlItem = NSMenuItem(title: "Quick Look", action: #selector(handleQuickLook), keyEquivalent: "")
        qlItem.target = self
        menu.addItem(qlItem)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: "Copy", action: #selector(handleCopy), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        if case .file = item.payload {
            let renameItem = NSMenuItem(title: "Rename…", action: #selector(handleRename), keyEquivalent: "")
            renameItem.target = self
            menu.addItem(renameItem)
        }

        menu.addItem(.separator())
        let removeItem = NSMenuItem(title: "Remove from Shelf", action: #selector(handleRemove), keyEquivalent: "")
        removeItem.target = self
        menu.addItem(removeItem)

        if case .file = item.payload {
            let trashItem = NSMenuItem(title: "Move to Trash", action: #selector(handleMoveToTrash), keyEquivalent: "")
            trashItem.target = self
            menu.addItem(trashItem)
        }

        return menu
    }

    @objc private func handleOpen() {
        if let id = item?.id { onDoubleClick?(id) }
    }

    @objc private func handleOpenWith(_ sender: NSMenuItem) {
        if let id = item?.id, let appURL = sender.representedObject as? URL {
            onOpenWith?(id, appURL)
        }
    }

    @objc private func handleQuickLook() {
        if let id = item?.id { onQuickLook?(id) }
    }

    @objc private func handleCopy() {
        guard !(HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited) else {
            return
        }
        if let item {
            ShelfItemRowView.writeItemToPasteboard(item, pasteboard: .general, copyFileObject: true)
        }
    }

    @objc private func handleRename() {
        if let id = item?.id { onRename?(id) }
    }

    @objc private func handleRemove() {
        if let id = item?.id { onRemove?(id) }
    }

    @objc private func handleMoveToTrash() {
        if let id = item?.id { onMoveToTrash?(id) }
    }

    private func setupUI() {
        wantsLayer = true
        layer?.cornerRadius = 10.0
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        thumbStage.translatesAutoresizingMaskIntoConstraints = false
        thumbStage.wantsLayer = true
        thumbStage.layer?.masksToBounds = false

        thumbContainer.translatesAutoresizingMaskIntoConstraints = false
        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerRadius = 7.0
        thumbContainer.layer?.cornerCurve = .continuous
        thumbContainer.layer?.masksToBounds = false
        thumbContainer.layer?.shadowColor = NSColor.black.cgColor
        thumbContainer.layer?.shadowRadius = 4.0
        thumbContainer.layer?.shadowOffset = CGSize(width: 0, height: -2)

        thumbClipView.translatesAutoresizingMaskIntoConstraints = false
        thumbClipView.wantsLayer = true
        thumbClipView.layer?.cornerRadius = 5.5
        thumbClipView.layer?.cornerCurve = .continuous
        thumbClipView.layer?.masksToBounds = true

        thumbImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbClipView.addSubview(thumbImageView)
        thumbContainer.addSubview(thumbClipView)
        thumbStage.addSubview(thumbContainer)

        titleLabel.font = ShelfAppearance.detailGridItemFont
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center
        titleLabel.usesSingleLineMode = false
        titleLabel.maximumNumberOfLines = 1

        metaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.alignment = .center
        metaLabel.maximumNumberOfLines = 1

        removeButton.translatesAutoresizingMaskIntoConstraints = false
        removeButton.bezelStyle = .inline
        removeButton.isBordered = false
        removeButton.wantsLayer = true
        removeButton.layer?.cornerRadius = 8.5
        removeButton.title = "×"
        removeButton.font = NSFont.systemFont(ofSize: 11, weight: .bold)
        removeButton.contentTintColor = .labelColor
        removeButton.toolTip = "Remove from shelf"
        removeButton.target = self
        removeButton.action = #selector(handleRemove)
        removeButton.isHidden = true

        addSubview(thumbStage)
        addSubview(titleLabel)
        addSubview(metaLabel)
        addSubview(removeButton)

        thumbWidthConstraint = thumbContainer.widthAnchor.constraint(equalToConstant: 58)
        thumbHeightConstraint = thumbContainer.heightAnchor.constraint(equalToConstant: 58)

        NSLayoutConstraint.activate([
            thumbStage.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            thumbStage.centerXAnchor.constraint(equalTo: centerXAnchor),
            thumbStage.widthAnchor.constraint(equalToConstant: 58),
            thumbStage.heightAnchor.constraint(equalToConstant: 58),

            thumbContainer.centerXAnchor.constraint(equalTo: thumbStage.centerXAnchor),
            thumbContainer.centerYAnchor.constraint(equalTo: thumbStage.centerYAnchor),
            thumbWidthConstraint,
            thumbHeightConstraint,

            thumbClipView.topAnchor.constraint(equalTo: thumbContainer.topAnchor, constant: 1.5),
            thumbClipView.leadingAnchor.constraint(equalTo: thumbContainer.leadingAnchor, constant: 1.5),
            thumbClipView.trailingAnchor.constraint(equalTo: thumbContainer.trailingAnchor, constant: -1.5),
            thumbClipView.bottomAnchor.constraint(equalTo: thumbContainer.bottomAnchor, constant: -1.5),

            thumbImageView.topAnchor.constraint(equalTo: thumbClipView.topAnchor),
            thumbImageView.leadingAnchor.constraint(equalTo: thumbClipView.leadingAnchor),
            thumbImageView.trailingAnchor.constraint(equalTo: thumbClipView.trailingAnchor),
            thumbImageView.bottomAnchor.constraint(equalTo: thumbClipView.bottomAnchor),

            titleLabel.topAnchor.constraint(equalTo: thumbStage.bottomAnchor, constant: 5),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),

            metaLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            metaLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            metaLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),

            removeButton.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            removeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            removeButton.widthAnchor.constraint(equalToConstant: 17),
            removeButton.heightAnchor.constraint(equalToConstant: 17)
        ])
    }

    private func applyDynamicColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = ShelfColorPalette.accentColor(for: shelfColor)
            let isDark = ShelfAppearance.isDarkAppearance(effectiveAppearance)

            if isSelectedTile {
                layer?.backgroundColor = accent.withAlphaComponent(0.18).cgColor
                layer?.borderWidth = 2.0
                layer?.borderColor = accent.withAlphaComponent(0.85).cgColor
            } else if isHovered {
                layer?.backgroundColor = ShelfAppearance.rowHoverBackgroundColor.cgColor
                layer?.borderWidth = 0.0
                layer?.borderColor = nil
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0.0
                layer?.borderColor = nil
            }

            let frameColor = isDark
                ? NSColor.white.withAlphaComponent(0.84)
                : NSColor.white.withAlphaComponent(0.96)
            thumbContainer.layer?.borderColor = usesPhotoFrame ? frameColor.cgColor : nil
            thumbContainer.layer?.backgroundColor = usesPhotoFrame ? frameColor.cgColor : NSColor.clear.cgColor
            thumbContainer.layer?.shadowOpacity = usesPhotoFrame ? (isDark ? 0.38 : 0.22) : 0.0
            removeButton.layer?.backgroundColor = (isDark
                ? NSColor.black.withAlphaComponent(0.55)
                : NSColor.white.withAlphaComponent(0.85)).cgColor
        }
    }
}
