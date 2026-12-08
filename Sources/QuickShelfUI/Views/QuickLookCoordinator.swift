import AppKit
import Foundation
import QuickLookUI
import QuickShelfCore

@MainActor
public final class QuickLookCoordinator: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    public private(set) var isPreviewActive: Bool = false
    public private(set) var previewURLs: [URL] = []
    public private(set) var previewItemIDs: [ShelfItemID] = []
    public private(set) var currentPreviewIndex: Int = 0

    /// Optional test override; when `nil`, uses `HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited`.
    public var isHeadlessOverride: Bool?

    /// Invoked when arrow keys are pressed while `QLPreviewPanel` is key.
    /// Return `true` if handled by the shelf.
    public var onKeyNavigation: ((_ keyCode: UInt16) -> Bool)?

    /// Invoked whenever preview transitions to inactive.
    public var onPreviewClosed: (() -> Void)?

    private weak var ownerPanel: NSPanel?
    private var isControllingSharedPanel: Bool = false
    private var materializationTask: Task<Void, Never>?
    private var previewGeneration: UInt64 = 0

    private var isHeadless: Bool {
        if let override = isHeadlessOverride {
            return override
        }
        return HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited
    }

    public init(ownerPanel: NSPanel? = nil) {
        self.ownerPanel = ownerPanel
        super.init()
    }

    public func attach(to panel: NSPanel) {
        ownerPanel = panel
    }

    /// Computes a safe Quick Look panel level strictly above `shelfLevel` and strictly below `.popUpMenu` (P0-10).
    public static func elevatedPreviewLevel(
        above shelfLevel: NSWindow.Level,
        currentPreviewLevel: NSWindow.Level = .floating
    ) -> NSWindow.Level {
        let minElevated = shelfLevel.rawValue + 1
        let maxAllowed = NSWindow.Level.popUpMenu.rawValue - 1
        let desired = max(currentPreviewLevel.rawValue, minElevated)
        return NSWindow.Level(rawValue: min(desired, maxAllowed))
    }

    public func togglePreview(for items: [ShelfItem], selectedIndex: Int = 0) {
        if isPreviewActive {
            closePreview()
        } else {
            openPreview(for: items, selectedIndex: selectedIndex)
        }
    }

    public func openPreview(for items: [ShelfItem], selectedIndex: Int = 0) {
        guard !items.isEmpty else {
            closePreview()
            return
        }

        materializationTask?.cancel()
        materializationTask = nil
        previewGeneration &+= 1
        let token = previewGeneration

        let clampedIndex = max(0, min(selectedIndex, items.count - 1))

        // Fast synchronous path when every item can resolve immediately without actor hops
        // (all `.file` and/or `.image` items via `TempDragFileCache.materializeSync`).
        if let syncResult = resolveSynchronouslyIfPossible(items: items) {
            guard !syncResult.urls.isEmpty else {
                closePreview()
                return
            }
            applyResolvedPreview(
                urls: syncResult.urls,
                itemIDs: syncResult.itemIDs,
                preferredIndex: clampedIndex,
                orderPanelFront: true
            )
            return
        }

        // Async materialization path for `.text` and `.url` items via `TempDragFileCache.shared`.
        isPreviewActive = true
        currentPreviewIndex = clampedIndex
        previewItemIDs = items.map(\.id)

        materializationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolved = await self.resolvePreviewURLsWithIDs(for: items)
            guard !Task.isCancelled, self.previewGeneration == token else { return }
            guard !resolved.urls.isEmpty else {
                self.closePreview()
                return
            }
            self.applyResolvedPreview(
                urls: resolved.urls,
                itemIDs: resolved.itemIDs,
                preferredIndex: clampedIndex,
                orderPanelFront: true
            )
        }
    }

    /// Async entry point useful for deterministic tests awaiting virtual `.text`/`.url`/`.image` materialization.
    public func openPreviewAsync(for items: [ShelfItem], selectedIndex: Int = 0) async {
        guard !items.isEmpty else {
            closePreview()
            return
        }
        materializationTask?.cancel()
        materializationTask = nil
        previewGeneration &+= 1
        let token = previewGeneration

        let resolved = await resolvePreviewURLsWithIDs(for: items)
        guard previewGeneration == token else { return }
        guard !resolved.urls.isEmpty else {
            closePreview()
            return
        }
        let clampedIndex = max(0, min(selectedIndex, resolved.urls.count - 1))
        applyResolvedPreview(
            urls: resolved.urls,
            itemIDs: resolved.itemIDs,
            preferredIndex: clampedIndex,
            orderPanelFront: true
        )
    }

    /// Updates an already-open Quick Look preview when shelf selection or items change.
    public func updateSelection(items: [ShelfItem], selectedIndex: Int) {
        guard isPreviewActive else { return }
        guard !items.isEmpty else {
            closePreview()
            return
        }

        materializationTask?.cancel()
        materializationTask = nil
        previewGeneration &+= 1
        let token = previewGeneration

        let clampedIndex = max(0, min(selectedIndex, items.count - 1))

        if let syncResult = resolveSynchronouslyIfPossible(items: items) {
            guard !syncResult.urls.isEmpty else {
                closePreview()
                return
            }
            applyResolvedPreview(
                urls: syncResult.urls,
                itemIDs: syncResult.itemIDs,
                preferredIndex: clampedIndex,
                orderPanelFront: false
            )
            return
        }

        materializationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolved = await self.resolvePreviewURLsWithIDs(for: items)
            guard !Task.isCancelled, self.previewGeneration == token, self.isPreviewActive else { return }
            guard !resolved.urls.isEmpty else {
                self.closePreview()
                return
            }
            self.applyResolvedPreview(
                urls: resolved.urls,
                itemIDs: resolved.itemIDs,
                preferredIndex: clampedIndex,
                orderPanelFront: false
            )
        }
    }

    public func closePreview() {
        materializationTask?.cancel()
        materializationTask = nil
        previewGeneration &+= 1

        let wasActive = isPreviewActive
        isPreviewActive = false
        previewURLs.removeAll()
        previewItemIDs.removeAll()
        currentPreviewIndex = 0

        if !isHeadless && isControllingSharedPanel && QLPreviewPanel.sharedPreviewPanelExists() {
            if let sharedPanel = QLPreviewPanel.shared() {
                sharedPanel.dataSource = nil
                sharedPanel.delegate = nil
                sharedPanel.orderOut(nil)
            }
            isControllingSharedPanel = false
        } else {
            isControllingSharedPanel = false
        }

        if wasActive {
            onPreviewClosed?()
        }
    }

    public func teardown() {
        closePreview()
        onKeyNavigation = nil
        onPreviewClosed = nil
        ownerPanel = nil
    }

    // MARK: - Responder Chain Delegation (called by ShelfPanel)

    nonisolated override public func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated {
            guard !isHeadless else { return false }
            return isPreviewActive || !previewURLs.isEmpty
        }
    }

    nonisolated override public func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            guard !isHeadless, let targetPanel = panel else { return }
            targetPanel.dataSource = self
            targetPanel.delegate = self

            let shelfLevel = ownerPanel?.level ?? NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)
            targetPanel.level = Self.elevatedPreviewLevel(above: shelfLevel, currentPreviewLevel: targetPanel.level)
            targetPanel.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])

            isControllingSharedPanel = true
            isPreviewActive = true

            targetPanel.reloadData()
            if !previewURLs.isEmpty {
                let clamped = max(0, min(currentPreviewIndex, previewURLs.count - 1))
                targetPanel.currentPreviewItemIndex = clamped
            }
        }
    }

    nonisolated override public func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            if let targetPanel = panel {
                targetPanel.dataSource = nil
                targetPanel.delegate = nil
            }
            isControllingSharedPanel = false
            let wasActive = isPreviewActive
            isPreviewActive = false
            if wasActive {
                onPreviewClosed?()
            }
        }
    }

    // MARK: - QLPreviewPanelDataSource (Swift 6 Verified Pattern)

    nonisolated public func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    nonisolated public func previewPanel(
        _ panel: QLPreviewPanel!,
        previewItemAt index: Int
    ) -> (any QLPreviewItem)! {
        let url: URL = MainActor.assumeIsolated {
            guard index >= 0 && index < previewURLs.count else {
                return URL(fileURLWithPath: "/dev/null")
            }
            return previewURLs[index]
        }
        return url as NSURL
    }

    // MARK: - QLPreviewPanelDelegate (Swift 6 Verified Pattern)

    nonisolated public func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        nonisolated(unsafe) let targetEvent = event
        return MainActor.assumeIsolated {
            handlePreviewEvent(targetEvent)
        }
    }

    private func handlePreviewEvent(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown else { return false }

        switch event.keyCode {
        case 49, 53: // Space or Escape closes Quick Look cleanly without closing the owning shelf
            closePreview()
            return true
        case 123, 124, 125, 126: // Arrow navigation
            if let onKeyNavigation, onKeyNavigation(event.keyCode) {
                return true
            }
            return false
        default:
            return false
        }
    }

    // MARK: - URL Resolution & Materialization

    public func resolvePreviewURLs(for items: [ShelfItem]) async -> [URL] {
        await resolvePreviewURLsWithIDs(for: items).urls
    }

    private func resolveSynchronouslyIfPossible(
        items: [ShelfItem]
    ) -> (urls: [URL], itemIDs: [ShelfItemID])? {
        // Check if any item requires async actor materialization (.text or .url)
        for item in items {
            switch item.payload {
            case .text, .url:
                return nil
            case .file, .image:
                continue
            }
        }

        var urls: [URL] = []
        var ids: [ShelfItemID] = []
        urls.reserveCapacity(items.count)
        ids.reserveCapacity(items.count)

        let tempBase: URL
        if isHeadless {
            tempBase = FileManager.default.temporaryDirectory
                .appendingPathComponent("QuickShelfHeadlessDragTemp", isDirectory: true)
                .standardizedFileURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            tempBase = caches
                .appendingPathComponent("com.quickshelf.QuickShelf", isDirectory: true)
                .appendingPathComponent("DragTemp", isDirectory: true)
                .standardizedFileURL
        }
        for item in items {
            switch item.payload {
            case .file(let filePayload):
                if ShelfStore.fileEntryExists(atPath: filePayload.url.path) {
                    urls.append(filePayload.url)
                    ids.append(item.id)
                }
            case .image(let imagePayload):
                if let url = try? TempDragFileCache.materializeSync(
                    pngData: imagePayload.pngData,
                    suggestedFileName: imagePayload.suggestedFileName,
                    in: tempBase
                ) {
                    urls.append(url)
                    ids.append(item.id)
                }
            case .text, .url:
                break
            }
        }
        return (urls, ids)
    }

    private func resolvePreviewURLsWithIDs(
        for items: [ShelfItem]
    ) async -> (urls: [URL], itemIDs: [ShelfItemID]) {
        var urls: [URL] = []
        var ids: [ShelfItemID] = []
        urls.reserveCapacity(items.count)
        ids.reserveCapacity(items.count)

        for item in items {
            if Task.isCancelled { break }
            switch item.payload {
            case .file(let filePayload):
                if ShelfStore.fileEntryExists(atPath: filePayload.url.path) {
                    urls.append(filePayload.url)
                    ids.append(item.id)
                }
            case .image(let imagePayload):
                if let url = try? await TempDragFileCache.shared.materializeImage(
                    pngData: imagePayload.pngData,
                    suggestedFileName: imagePayload.suggestedFileName
                ) {
                    urls.append(url)
                    ids.append(item.id)
                }
            case .text(let textPayload):
                if let url = try? await TempDragFileCache.shared.materializeText(
                    plainText: textPayload.plainText,
                    rtfData: textPayload.rtfData,
                    suggestedFileName: item.title
                ) {
                    urls.append(url)
                    ids.append(item.id)
                }
            case .url(let urlPayload):
                if let url = try? await TempDragFileCache.shared.materializeWebloc(
                    url: urlPayload.url,
                    title: urlPayload.title
                ) {
                    urls.append(url)
                    ids.append(item.id)
                }
            }
        }
        return (urls, ids)
    }

    private func applyResolvedPreview(
        urls: [URL],
        itemIDs: [ShelfItemID],
        preferredIndex: Int,
        orderPanelFront: Bool
    ) {
        previewURLs = urls
        previewItemIDs = itemIDs
        currentPreviewIndex = max(0, min(preferredIndex, max(0, urls.count - 1)))
        isPreviewActive = !urls.isEmpty

        guard !isHeadless, !urls.isEmpty else { return }

        guard let sharedPanel = QLPreviewPanel.shared() else { return }
        if orderPanelFront {
            if let ownerPanel, !ownerPanel.isKeyWindow {
                ownerPanel.makeKey()
            }
            sharedPanel.updateController()
            if !isControllingSharedPanel {
                beginPreviewPanelControl(sharedPanel)
            }
            let shelfLevel = ownerPanel?.level ?? NSWindow.Level(rawValue: NSWindow.Level.modalPanel.rawValue + 1)
            sharedPanel.level = Self.elevatedPreviewLevel(above: shelfLevel, currentPreviewLevel: sharedPanel.level)
            sharedPanel.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
            sharedPanel.makeKeyAndOrderFront(nil)
        } else if isControllingSharedPanel {
            sharedPanel.reloadData()
            sharedPanel.currentPreviewItemIndex = currentPreviewIndex
        }
    }
}
