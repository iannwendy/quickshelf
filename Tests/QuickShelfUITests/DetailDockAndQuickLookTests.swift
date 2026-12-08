import AppKit
import Foundation
import QuickLookUI
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("Detail View, Dock, Quick Look, and Command Bar Tests", .serialized)
@MainActor
struct DetailDockAndQuickLookTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfDetailDock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 40, height: Int = 30) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func drainRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: - Inline Detail View (P1-09, P1-06, P2-02)

    @Test("Inline Detail View expands top-center anchored inside Notch-safe visibleFrame and toggles Grid/List")
    func detailViewTopAnchoredExpansionAndLayoutToggle() throws {
        ensureTestAppInitialized()
        let safeVisible = CGRect(x: 0, y: 0, width: 1440, height: 863) // Simulates 37pt Notch top cutout

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.setVisibleFrameForTesting(safeVisible)
        controller.showNear(origin: CGPoint(x: 620, y: 500))
        defer { controller.closeImmediately() }

        for i in 1...6 {
            _ = store.append(payloads: [.text(TextPayload(plainText: "Snippet #\(i)"))])
        }
        controller.handleDropViewUpdate()

        let compactFrame = controller.currentFrame
        #expect(compactFrame.size == ShelfAppearance.compactSize)

        let genBefore = controller.animationGeneration
        controller.setDetailExpanded(true, animated: false)
        #expect(controller.isDetailExpanded == true)
        #expect(controller.animationGeneration > genBefore)

        let expandedGrid = controller.currentFrame
        #expect(expandedGrid.width == ShelfAppearance.detailGridWidth)
        #expect(expandedGrid.height <= ShelfAppearance.detailMaxHeight)
        #expect(abs(expandedGrid.maxY - compactFrame.maxY) <= 1.0, "Top edge must stay anchored on downward growth")
        #expect(abs(expandedGrid.midX - compactFrame.midX) <= 1.0, "Horizontal center must stay anchored")
        #expect(safeVisible.contains(expandedGrid))
        controller.dropView.layoutSubtreeIfNeeded()
        #expect(controller.dropView.hasAmbiguousLayout == false)

        // Switch to List layout -> width updates to 308pt cleanly
        controller.dropView.detailView.layoutMode = .list
        let expandedList = controller.currentFrame
        #expect(expandedList.width == ShelfAppearance.detailListWidth)
        #expect(expandedList.height <= ShelfAppearance.detailMaxHeight)
        #expect(safeVisible.contains(expandedList))
        controller.dropView.layoutSubtreeIfNeeded()
        #expect(controller.dropView.hasAmbiguousLayout == false)

        // Collapse back to 196x196 compact keeping top-center anchored
        controller.setDetailExpanded(false, animated: false)
        #expect(controller.isDetailExpanded == false)
        #expect(controller.currentFrame.size == ShelfAppearance.compactSize)
        #expect(abs(controller.currentFrame.maxY - expandedList.maxY) <= 1.0)
    }

    @Test("Detail View multi-select (Cmd+Click, Shift+Click, Select All, arrows) and safe URL opening (P2-02)")
    func detailSelectionNavigationAndSafeURLOpen() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let file1 = tempDir.appendingPathComponent("Alpha.txt")
        try Data("A".utf8).write(to: file1)

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let items = store.append(payloads: [
            .file(FilePayload(url: file1, displayName: "Alpha.txt", isDirectory: false, fileSizeBytes: 1)),
            .url(URLPayload(url: URL(string: "https://swift.org")!, title: "Swift")),
            .url(URLPayload(url: URL(string: "javascript:alert(1)")!, title: "Evil")),
            .text(TextPayload(plainText: "Fourth item"))
        ])

        let detail = ShelfDetailView(shelfID: store.id, layoutMode: .list)
        detail.reload(items: items)

        // Single click item 0
        detail.handleItemSelection(itemID: items[0].id, modifiers: [])
        #expect(detail.selectedItemIDs == [items[0].id])

        // Cmd+Click item 2 toggles into multi-selection
        detail.handleItemSelection(itemID: items[2].id, modifiers: [.command])
        #expect(detail.selectedItemIDs == [items[0].id, items[2].id])

        // Shift+Click item 3 range-selects from anchor (items[2]) to items[3]
        detail.handleItemSelection(itemID: items[3].id, modifiers: [.shift])
        #expect(detail.selectedItemIDs == [items[2].id, items[3].id])

        // Select All
        detail.selectAll()
        #expect(detail.selectedItemIDs.count == 4)

        // Arrow navigation moves single selection
        detail.handleItemSelection(itemID: items[0].id, modifiers: [])
        #expect(detail.navigateSelection(keyCode: 125, extendSelection: false) == true) // Down
        #expect(detail.selectedItemIDs == [items[1].id])

        // P2-02: Opening https:// is allowed; javascript: is blocked!
        var errorCount = 0
        detail.onErrorMessage = { _ in errorCount += 1 }
        detail.openItems(ids: [items[1].id])
        #expect(detail.lastOpenedURLsForTesting == [URL(string: "https://swift.org")!])
        #expect(errorCount == 0)

        detail.openItems(ids: [items[2].id])
        #expect(errorCount == 1)
    }

    @Test("Detail View inline file rename updates disk and ShelfStore atomically")
    func detailInlineFileRename() async throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let originalFile = tempDir.appendingPathComponent("Draft.txt")
        try Data("Important report".utf8).write(to: originalFile)

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 200, y: 200))
        defer { controller.closeImmediately() }

        let inserted = store.append(payloads: [
            .file(PasteboardCodec.makeFilePayload(url: originalFile))
        ])
        controller.setDetailExpanded(true, animated: false)
        controller.dropView.detailView.beginInlineRename(itemID: inserted[0].id)
        #expect(controller.dropView.detailView.isInlineRenaming == true)

        controller.dropView.detailView.commitInlineRename(proposedName: "Final_Report.txt")

        let expectedURL = tempDir.appendingPathComponent("Final_Report.txt")
        let deadline = Date().addingTimeInterval(2.0)
        while !FileManager.default.fileExists(atPath: expectedURL.path) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(FileManager.default.fileExists(atPath: expectedURL.path))
        #expect(!FileManager.default.fileExists(atPath: originalFile.path))
        if case .file(let updated) = store.items.first?.payload {
            #expect(updated.url.lastPathComponent == "Final_Report.txt")
        } else {
            Issue.record("Expected ShelfStore file URL to update after inline rename")
        }
    }

    // MARK: - Dock to Screen Edge & Multi-Monitor Safety (P1-05)

    @Test("P1-05: ShelfDockController suppresses interior multi-monitor edges and enforces 120ms outer-edge dwell")
    func dockInteriorEdgeSuppressionAndDwellHysteresis() {
        ensureTestAppInitialized()
        let dock = ShelfDockController()
        dock.snapToScreenEdge = true

        let leftMonitor = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let rightMonitor = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let allScreens = [leftMonitor, rightMonitor]

        // Shelf dragged against the INTERIOR bridge x = 0 on rightMonitor (left edge) -> MUST NOT dock!
        let interiorBridgeFrame = CGRect(x: 4, y: 400, width: 196, height: 196)
        #expect(dock.candidateAutoDockEdge(for: interiorBridgeFrame, on: rightMonitor, allScreenFrames: allScreens) == nil)
        #expect(dock.evaluateDragMove(panelFrame: interiorBridgeFrame, screenFrame: rightMonitor, allScreenFrames: allScreens, now: 10.0) == nil)
        #expect(dock.evaluateDragMove(panelFrame: interiorBridgeFrame, screenFrame: rightMonitor, allScreenFrames: allScreens, now: 10.5) == nil)

        // Shelf dragged against the OUTER right edge x = 1440 -> requires >= 120ms dwell
        let outerRightFrame = CGRect(x: 1440 - 196 - 6, y: 400, width: 196, height: 196)
        #expect(dock.candidateAutoDockEdge(for: outerRightFrame, on: rightMonitor, allScreenFrames: allScreens) == .right)
        #expect(dock.evaluateDragMove(panelFrame: outerRightFrame, screenFrame: rightMonitor, allScreenFrames: allScreens, now: 20.00) == nil)
        #expect(dock.evaluateDragMove(panelFrame: outerRightFrame, screenFrame: rightMonitor, allScreenFrames: allScreens, now: 20.06) == nil)
        #expect(dock.evaluateDragMove(panelFrame: outerRightFrame, screenFrame: rightMonitor, allScreenFrames: allScreens, now: 20.15) == .right)

        // Shelf dragged against the OUTER left edge x = -1920 on leftMonitor -> allowed after dwell
        let outerLeftFrame = CGRect(x: -1914, y: 400, width: 196, height: 196)
        #expect(dock.candidateAutoDockEdge(for: outerLeftFrame, on: leftMonitor, allScreenFrames: allScreens) == .left)
    }

    @Test("Dock / Undock transitions panel to flush 26x112 tab and restores frame cleanly")
    func dockAndUndockLifecycle() {
        ensureTestAppInitialized()
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        _ = store.append(payloads: [.text(TextPayload(plainText: "Docked item"))])

        let controller = ShelfWindowController(store: store)
        controller.setVisibleFrameForTesting(visible)
        controller.showNear(origin: CGPoint(x: 500, y: 400))
        defer { controller.closeImmediately() }

        let beforeFrame = controller.currentFrame
        controller.dock(to: .left, animated: false)
        #expect(controller.isDocked == true)
        #expect(controller.dockController.dockedEdge == .left)
        #expect(store.dockEdge == .left)
        #expect(controller.currentFrame.minX == visible.minX)
        #expect(controller.currentFrame.size == ShelfAppearance.dockedTabSize)

        // Verify docked tab & tooltip views have zero layout ambiguity
        if let tabView = controller.panel.contentView {
            tabView.layoutSubtreeIfNeeded()
            #expect(tabView.hasAmbiguousLayout == false)
        }
        let tooltip = controller.dockController.makeTooltipPillView(title: "Design Assets", subtitle: "4 items", shelfColor: .blue)
        tooltip.frame = NSRect(x: 0, y: 0, width: 160, height: 30)
        tooltip.layoutSubtreeIfNeeded()
        #expect(tooltip.hasAmbiguousLayout == false)

        // Undock restores compact dropView and frame
        controller.undock(animated: false)
        #expect(controller.isDocked == false)
        #expect(store.dockEdge == nil)
        #expect(controller.panel.contentView === controller.dropView)
        #expect(controller.currentFrame.size == beforeFrame.size)
    }

    // MARK: - Quick Look Coordinator (P0-10, P0-14)

    @Test("P0-10 & P0-14: QuickLookCoordinator level sits strictly above ShelfPanel (< popUpMenu) and cleans up on close")
    func quickLookLevelMathVirtualMaterializationAndCloseTeardown() async throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleFile = tempDir.appendingPathComponent("preview.txt")
        try Data("Quick Look preview text".utf8).write(to: sampleFile)

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 300, y: 300))

        // P0-10: Elevated preview level MUST sit strictly above ShelfPanel and below .popUpMenu
        let shelfLevel = controller.panel.level
        let elevatedFromFloating = QuickLookCoordinator.elevatedPreviewLevel(above: shelfLevel, currentPreviewLevel: .floating)
        let elevatedFromModal = QuickLookCoordinator.elevatedPreviewLevel(above: shelfLevel, currentPreviewLevel: .modalPanel)
        #expect(elevatedFromFloating.rawValue > shelfLevel.rawValue)
        #expect(elevatedFromFloating.rawValue < NSWindow.Level.popUpMenu.rawValue)
        #expect(elevatedFromModal.rawValue > shelfLevel.rawValue)
        #expect(elevatedFromModal.rawValue < NSWindow.Level.popUpMenu.rawValue)

        // Materializes disk file + virtual image + virtual text + virtual URL without ordering any window on screen
        let items = store.append(payloads: [
            .file(PasteboardCodec.makeFilePayload(url: sampleFile)),
            .image(ImagePayload(pngData: makeSamplePNGData(), pixelWidth: 40, pixelHeight: 30, suggestedFileName: "shot.png")),
            .text(TextPayload(plainText: "Virtual text preview")),
            .url(URLPayload(url: URL(string: "https://apple.com")!, title: "Apple"))
        ])

        await controller.quickLookCoordinator.openPreviewAsync(for: items, selectedIndex: 1)
        #expect(controller.quickLookCoordinator.isPreviewActive == true)
        #expect(controller.quickLookCoordinator.previewURLs.count == 4)
        #expect(controller.quickLookCoordinator.currentPreviewIndex == 1)
        #expect(controller.quickLookCoordinator.numberOfPreviewItems(in: nil) == 4)
        for url in controller.quickLookCoordinator.previewURLs {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        // Pressing Esc while Quick Look is active closes Quick Look ONLY (does NOT close shelf!)
        controller.panel.cancelOperation(nil)
        #expect(controller.quickLookCoordinator.isPreviewActive == false)
        #expect(controller.isPresented == true)

        // Re-open Quick Look and close shelf -> coordinator tears down cleanly with 0 dangling URLs
        await controller.quickLookCoordinator.openPreviewAsync(for: items, selectedIndex: 0)
        #expect(controller.quickLookCoordinator.isPreviewActive == true)
        controller.closeImmediately()
        #expect(controller.quickLookCoordinator.isPreviewActive == false)
        #expect(controller.quickLookCoordinator.previewURLs.isEmpty)
    }

    // MARK: - Command Bar & Quick Actions Wiring

    @Test("CommandBarPopover fuzzy filters contextually and dispatches shelf & offline Quick Actions")
    func commandBarFilteringAndActionDispatch() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imgURL = tempDir.appendingPathComponent("hero.png")
        try makeSamplePNGData(width: 64, height: 48).write(to: imgURL)

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 300, y: 300))
        defer { controller.closeImmediately() }

        // 1. Text-only shelf hides image-only actions (Resize/Convert/Compress Images)
        _ = store.append(payloads: [.text(TextPayload(plainText: "Only text"))])
        let textEntries = controller.dropView.buildCommandBarEntries()
        #expect(textEntries.contains(where: { $0.id == "action.zip" }))
        #expect(!textEntries.contains(where: { $0.id == "action.compressImages" }))

        // 2. Adding image file unlocks all image + PDF + file actions
        _ = store.append(payloads: [.file(PasteboardCodec.makeFilePayload(url: imgURL))])
        let fullEntries = controller.dropView.buildCommandBarEntries()
        #expect(fullEntries.contains(where: { $0.id == "action.compressImages" }))
        #expect(fullEntries.contains(where: { $0.id == "action.mergePDF" }))
        #expect(fullEntries.contains(where: { $0.id == "action.ocr" }))
        #expect(fullEntries.contains(where: { $0.id == "color.purple" }))

        // 3. Fuzzy search + keyboard selection + execute dispatches color change cleanly
        controller.dropView.openCommandBar()
        let cmdBar = controller.dropView.commandBar
        #expect(cmdBar.isShown == true)
        cmdBar.contentView.layoutSubtreeIfNeeded()
        #expect(cmdBar.contentView.hasAmbiguousLayout == false)

        cmdBar.setQuery("purple")
        #expect(cmdBar.filteredEntries.first?.id == "color.purple")
        _ = cmdBar.executeSelected()
        #expect(cmdBar.isShown == false)
        #expect(store.color == .purple)

        // 4. Action menu builds cleanly with all offline actions & color swatches
        let actionMenu = controller.dropView.buildActionMenu()
        #expect(actionMenu.items.contains(where: { $0.title == "Compress to ZIP" }))
        #expect(actionMenu.items.contains(where: { $0.title == "Create / Merge PDF" }))
        #expect(actionMenu.items.contains(where: { $0.title == "OCR Extract Text" }))
        #expect(actionMenu.items.contains(where: { $0.title == "Compress Images" }))
    }

    @Test("P1-06: Option+Click Clear keeps shelf open and resets to manual awaitingInitialDrop")
    func optionClickClearKeepsShelfOpen() throws {
        ensureTestAppInitialized()
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let store = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let ctrl = try #require(coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController)
        _ = store.append(payloads: [.text(TextPayload(plainText: "Clear me"))])
        ctrl.handleDropViewUpdate()
        #expect(store.items.count == 1)

        // Simulate Option-Click × via headerView.onCloseOrClear(true)
        ctrl.dropView.headerView.onCloseOrClear?(true)
        #expect(store.items.isEmpty)
        #expect(store.state == .awaitingInitialDrop(reason: .manual))
        #expect(coordinator.shelfManager.store(for: store.id) != nil)
        #expect(ctrl.isPresented == true)
    }

    @Test("Wave 3 QA: Filtered Quick Look maps to allItems index, multi-step Shift+Arrow extends across 4+ items, and Shift+Left/Right only docks when compact")
    func filteredQuickLookIndexMultiStepShiftSelectionAndDockPrecedence() throws {
        ensureTestAppInitialized()
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.setVisibleFrameForTesting(visible)
        controller.showNear(origin: CGPoint(x: 500, y: 400))
        defer { controller.closeImmediately() }

        let items = store.append(payloads: [
            .text(TextPayload(plainText: "Alpha note")),
            .text(TextPayload(plainText: "Beta note")),
            .text(TextPayload(plainText: "Gamma note")),
            .text(TextPayload(plainText: "Delta note")),
            .text(TextPayload(plainText: "Epsilon note"))
        ])
        controller.setDetailExpanded(true, animated: false)
        let detail = controller.dropView.detailView
        detail.layoutMode = .grid

        // 1. Filtered Quick Look index maps back to `allItems` (Gamma is index 2, NOT 0 in displayedItems)
        detail.searchQuery = "Gamma"
        #expect(detail.displayedItems.count == 1)
        detail.handleItemSelection(itemID: items[2].id, modifiers: [])
        #expect(detail.selectedItemIndexForQuickLook() == 2)

        // Clear search filter for multi-step Shift+Arrow test
        detail.searchQuery = ""
        #expect(detail.displayedItems.count == 5)
        detail.handleItemSelection(itemID: items[0].id, modifiers: [])

        let makeArrowKey = { (keyCode: UInt16, mods: NSEvent.ModifierFlags) -> NSEvent in
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: controller.panel.windowNumber,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        // 2. Pressing Shift+Right 3 times in expanded Detail View extends selection to 4 items and NEVER docks
        controller.panel.keyDown(with: makeArrowKey(124, [.shift]))
        #expect(detail.selectedItemIDs == Set([items[0].id, items[1].id]))
        controller.panel.keyDown(with: makeArrowKey(124, [.shift]))
        #expect(detail.selectedItemIDs == Set([items[0].id, items[1].id, items[2].id]))
        controller.panel.keyDown(with: makeArrowKey(124, [.shift]))
        #expect(detail.selectedItemIDs == Set([items[0].id, items[1].id, items[2].id, items[3].id]))
        #expect(controller.isDocked == false)

        // Stepping back with Shift+Left shrinks selection cleanly from focus back to index 2
        controller.panel.keyDown(with: makeArrowKey(123, [.shift]))
        #expect(detail.selectedItemIDs == Set([items[0].id, items[1].id, items[2].id]))
        #expect(controller.isDocked == false)

        // 3. Collapsing back to compact mode restores Shift+Right -> Dock to right screen edge
        controller.setDetailExpanded(false, animated: false)
        controller.panel.keyDown(with: makeArrowKey(124, [.shift]))
        #expect(controller.isDocked == true)
        #expect(controller.dockController.dockedEdge == .right)
    }

    @Test("Wave 3 QA: Docked tab registers GIF, rejects self-drop, and supports inter-shelf .move drop")
    func dockedTabSelfDropRejectionGifAndInterShelfMove() throws {
        ensureTestAppInitialized()
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let storeA = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let ctrlA = ShelfWindowController(store: storeA)
        ctrlA.setVisibleFrameForTesting(visible)
        ctrlA.showNear(origin: CGPoint(x: 300, y: 400))
        defer { ctrlA.closeImmediately() }
        _ = storeA.append(payloads: [.text(TextPayload(plainText: "Shelf A item"))])

        let storeB = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let ctrlB = ShelfWindowController(store: storeB)
        ctrlB.setVisibleFrameForTesting(visible)
        ctrlB.showNear(origin: CGPoint(x: 700, y: 400))
        defer { ctrlB.closeImmediately() }
        _ = storeB.append(payloads: [.text(TextPayload(plainText: "Shelf B transfer item"))])

        ctrlA.dock(to: .left, animated: false)
        let tabView = try #require(ctrlA.panel.contentView as? ShelfDockedTabView)

        // 1. GIF type is registered alongside PNG/JPEG/HEIC/WebP
        #expect(tabView.registeredDraggedTypes.contains(NSPasteboard.PasteboardType("com.compuserve.gif")))

        // 2. Self-drop from Shelf A is strictly rejected
        let selfPB = NSPasteboard.withUniqueName()
        defer { selfPB.releaseGlobally() }
        selfPB.setString("Self drag", forType: .string)
        let selfInfo = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: selfPB,
            draggingSource: ctrlA.dropView
        )
        #expect(tabView.draggingEntered(selfInfo).isEmpty)
        #expect(tabView.performDragOperation(selfInfo) == false)
        #expect(storeA.items.count == 1)

        // 3. Inter-shelf drop from Shelf B returns .move and appends item cleanly to Shelf A
        let transferPB = NSPasteboard.withUniqueName()
        defer { transferPB.releaseGlobally() }
        let prep = DragPayloadBuilder.prepareDragOut(items: storeB.items, sourceShelfID: storeB.id)
        guard case .ready(let writers, _) = prep else {
            Issue.record("Expected ready inter-shelf writers")
            return
        }
        transferPB.writeObjects(writers)
        let transferInfo = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: transferPB,
            draggingSource: ctrlB.dropView
        )
        #expect(tabView.draggingEntered(transferInfo) == .move)
        #expect(tabView.performDragOperation(transferInfo) == true)
        #expect(storeA.items.count == 2)
    }
}
