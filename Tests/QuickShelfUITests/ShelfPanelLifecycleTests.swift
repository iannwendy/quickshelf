import AppKit
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("ShelfPanel Lifecycle Tests", .serialized)
@MainActor
struct ShelfPanelLifecycleTests {
    private func drainMainRunLoop(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    @Test("ShelfPanel configuration, nonactivating floating behavior, and Esc key dismissal")
    func panelFlagsAndEscapeHandling() throws {
        ensureTestAppInitialized()
        let panel = ShelfPanel(contentRect: NSRect(x: 100, y: 100, width: 280, height: 220))
        defer { panel.close() }

        #expect(panel.isReleasedWhenClosed == false)
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(panel.canBecomeMain == false)
        #expect(panel.level.rawValue > NSWindow.Level.modalPanel.rawValue)
        #expect(panel.level.rawValue < NSWindow.Level.popUpMenu.rawValue)
        #expect(panel.hidesOnDeactivate == false)
        #expect(panel.becomesKeyOnlyIfNeeded == false)
        #expect(panel.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(panel.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(panel.collectionBehavior.contains(.stationary))
        #expect(panel.collectionBehavior.contains(.ignoresCycle))

        var escCount = 0
        panel.onEscapePressed = { escCount += 1 }
        panel.cancelOperation(nil)
        #expect(escCount == 1)

        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        panel.keyDown(with: escEvent)
        #expect(escCount == 2)
    }

    @Test("Shake trigger opens shelf <= 300ms and auto-closes after empty grace timeout")
    func shakeSpawnsShelfAndGraceTimeoutClosesIt() throws {
        ensureTestAppInitialized()
        let shelfConfig = ShelfConfiguration(emptyShakeGraceDuration: 0.08, isHeadlessTesting: true)
        let coordinator = AppCoordinator(shelfConfiguration: shelfConfig)
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let samples = [
            ShakeSample(location: CGPoint(x: 400, y: 400), timestamp: 10.00, isLeftButtonDown: true, isDragActive: true),
            ShakeSample(location: CGPoint(x: 485, y: 402), timestamp: 10.05, isLeftButtonDown: true, isDragActive: true),
            ShakeSample(location: CGPoint(x: 395, y: 398), timestamp: 10.10, isLeftButtonDown: true, isDragActive: true),
            ShakeSample(location: CGPoint(x: 490, y: 401), timestamp: 10.15, isLeftButtonDown: true, isDragActive: true),
            ShakeSample(location: CGPoint(x: 390, y: 399), timestamp: 10.20, isLeftButtonDown: true, isDragActive: true)
        ]

        let startWall = ContinuousClock.now
        for s in samples {
            coordinator.handleShakeSample(s, visibleFrame: visible)
        }
        let elapsedWall = startWall.duration(to: .now)
        #expect(elapsedWall < .milliseconds(300))

        #expect(coordinator.shelfManager.stores.count == 1)
        let storeID = try #require(coordinator.shelfManager.orderedShelfIDs.first)
        let controller = try #require(coordinator.shelfManager.presenter(for: storeID) as? ShelfWindowController)
        #expect(controller.isPresented == true)
        #expect(controller.panel.isVisible == false)

        // Drain past emptyShakeGraceDuration (0.08s) -> should auto-close
        drainMainRunLoop(for: 0.25)
        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(controller.isPresented == false)
    }

    @Test("Drag hover pauses grace timer; dropping item keeps shelf open; emptying auto-closes")
    func hoverPausesGraceAndPopulatedToEmptyAutoCloses() throws {
        ensureTestAppInitialized()
        let shelfConfig = ShelfConfiguration(emptyShakeGraceDuration: 0.08, isHeadlessTesting: true)
        let coordinator = AppCoordinator(shelfConfiguration: shelfConfig)
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = coordinator.shelfManager.openShelf(
            reason: .shake,
            cursorLocation: CGPoint(x: 500, y: 500),
            visibleFrame: visible
        )
        let controller = try #require(coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.setString("Dropped while hovering", forType: .string)
        let info = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pb)

        // Hover over shelf -> pauses grace timer past 0.08s
        #expect(!controller.dropView.draggingEntered(info).isEmpty)
        drainMainRunLoop(for: 0.16)
        #expect(coordinator.shelfManager.store(for: store.id) != nil)

        // Perform drop -> shelf stays open permanently
        #expect(controller.dropView.performDragOperation(info) == true)
        drainMainRunLoop(for: 0.16)
        #expect(coordinator.shelfManager.store(for: store.id) != nil)
        #expect(store.state == .populated)
        #expect(store.items.count == 1)

        // Remove only item -> auto-closes shelf cleanly
        store.removeItem(id: store.items[0].id)
        #expect(coordinator.shelfManager.store(for: store.id) == nil)
        #expect(controller.isPresented == false)
    }

    @Test("Manual shelf stays open past grace window until explicitly closed")
    func manualShelfStaysOpenUntilClosed() throws {
        ensureTestAppInitialized()
        let shelfConfig = ShelfConfiguration(emptyShakeGraceDuration: 0.06, isHeadlessTesting: true)
        let coordinator = AppCoordinator(shelfConfiguration: shelfConfig)
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        coordinator.openManualShelf()
        #expect(coordinator.shelfManager.stores.count == 1)
        let storeID = try #require(coordinator.shelfManager.orderedShelfIDs.first)
        let controller = try #require(coordinator.shelfManager.presenter(for: storeID) as? ShelfWindowController)

        drainMainRunLoop(for: 0.20)
        #expect(coordinator.shelfManager.store(for: storeID) != nil)
        #expect(controller.isPresented == true)
        #expect(controller.panel.isVisible == false)

        // Close via Esc (both cancelOperation and keyDown keyCode 53)
        controller.panel.cancelOperation(nil)
        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(controller.isPresented == false)

        coordinator.openManualShelf()
        let secondID = try #require(coordinator.shelfManager.orderedShelfIDs.first)
        let secondCtrl = try #require(coordinator.shelfManager.presenter(for: secondID) as? ShelfWindowController)
        #expect(secondCtrl.isPresented == true)
        let escEvent = try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: secondCtrl.panel.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: 53
        ))
        secondCtrl.panel.keyDown(with: escEvent)
        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(secondCtrl.isPresented == false)
    }

    @Test("ShelfItemRowView blocks window move so dragging items never drags the shelf window")
    func rowViewDisablesWindowBackgroundDrag() {
        ensureTestAppInitialized()
        let item = ShelfItem(payload: .text(TextPayload(plainText: "Drag me")))
        let row = ShelfItemRowView(item: item, onRemove: { _ in }, onBeginDrag: { _, _ in })
        #expect(row.mouseDownCanMoveWindow == false)
    }

    @Test("MouseShakeMonitor late-entry drag pasteboard detection and Shift-while-dragging trigger")
    func monitorLateEntryAndShiftTrigger() {
        ensureTestAppInitialized()
        var samples: [ShakeSample] = []
        var shiftTriggers: [CGPoint] = []
        let monitor = MouseShakeMonitor(
            onSample: { samples.append($0) },
            onShiftDragTrigger: { shiftTriggers.append($0) }
        )

        // Simulate idle changeCount=10, then .leftMouseDown swallowed while CoreDrag bumped changeCount to 11
        monitor.seedIdleDragChangeCountForTesting(10)
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 300, y: 300),
            timestamp: 1.0,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            shiftDown: false
        )
        #expect(samples.count == 1)
        #expect(samples[0].isDragActive == true)

        // Pressing Shift while actively dragging triggers once, and holding Shift does not spam
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 320, y: 310),
            timestamp: 1.05,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            shiftDown: true
        )
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 330, y: 315),
            timestamp: 1.08,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            shiftDown: true
        )
        #expect(shiftTriggers.count == 1)

        // Release resets idle baseline cleanly
        monitor.processSyntheticEventForTesting(
            type: .leftMouseUp,
            location: CGPoint(x: 330, y: 315),
            timestamp: 1.12,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: false,
            shiftDown: false
        )
        #expect(samples.last?.isDragActive == false)
    }

    @Test("AppCoordinator opens populated shelf from clipboard pasteboard")
    func clipboardShelfCreation() throws {
        ensureTestAppInitialized()
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.setString("Clipboard quick note", forType: .string)

        let store = try #require(coordinator.openShelfFromClipboard(
            pasteboard: pb,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        ))
        #expect(store.items.count == 1)
        #expect(coordinator.shelfManager.stores.count == 1)
    }

    @Test("P0-05: Deep hitTest across ShelfItemRowView and ShelfDropView interactive controls never moves window")
    func deepHitTestDisablesWindowMoveOnInteractiveSubtrees() {
        ensureTestAppInitialized()
        let item = ShelfItem(payload: .text(TextPayload(plainText: "Drag item safely without moving shelf")))
        let row = ShelfItemRowView(item: item, onRemove: { _ in }, onBeginDrag: { _, _ in })
        row.frame = NSRect(x: 0, y: 0, width: 288, height: 44)
        row.layoutSubtreeIfNeeded()
        #expect(row.hasAmbiguousLayout == false)

        // Probe icon center, title center, subtitle center, badge area, and remove button
        let probePoints: [NSPoint] = [
            NSPoint(x: 22, y: 22),   // icon
            NSPoint(x: 110, y: 30),  // title
            NSPoint(x: 110, y: 12),  // subtitle
            NSPoint(x: 240, y: 22),  // kind badge
            NSPoint(x: 274, y: 22)   // remove button
        ]
        for point in probePoints {
            let hit = row.hitTest(point)
            #expect(hit != nil, "Expected hit view at \(point)")
            #expect(hit?.mouseDownCanMoveWindow == false, "Hit view \(String(describing: hit)) at \(point) must NOT allow window drag")
        }

        // Also probe compact ShelfDropView: stack center & title pill must block window drag; header grabber allows it
        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        _ = store.append(payloads: [.text(TextPayload(plainText: "Compact stack item"))])
        let dropView = ShelfDropView(store: store, frame: NSRect(origin: .zero, size: ShelfAppearance.compactSize))
        dropView.layoutSubtreeIfNeeded()
        #expect(dropView.hasAmbiguousLayout == false)

        let stackCenter = dropView.hitTest(NSPoint(x: 98, y: 98))
        #expect(stackCenter?.mouseDownCanMoveWindow == false)

        let titleCenter = dropView.hitTest(NSPoint(x: 98, y: 22))
        #expect(titleCenter?.mouseDownCanMoveWindow == false)

        // Top-left close button & top-right pin/more buttons must NOT move window
        let closeHit = dropView.hitTest(NSPoint(x: 20, y: 174))
        #expect(closeHit?.mouseDownCanMoveWindow == false)

        // Center grabber bar / empty header background MUST allow moving the shelf panel
        let grabberHit = dropView.hitTest(NSPoint(x: 98, y: 174))
        #expect(grabberHit?.mouseDownCanMoveWindow == true)
    }

    @Test("P0-11: Escape closes ONLY the key shelf, never nukes other shelves, and respects NSTextView field editors")
    func unifiedResponderChainEscapeAndTextEditorProtection() throws {
        ensureTestAppInitialized()
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let storeA = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 300, y: 400), visibleFrame: visible)
        let storeB = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 700, y: 400), visibleFrame: visible)
        let ctrlA = try #require(coordinator.shelfManager.presenter(for: storeA.id) as? ShelfWindowController)
        let ctrlB = try #require(coordinator.shelfManager.presenter(for: storeB.id) as? ShelfWindowController)

        _ = storeA.append(payloads: [.text(TextPayload(plainText: "Shelf A item"))])
        _ = storeB.append(payloads: [.text(TextPayload(plainText: "Shelf B item"))])

        // 1. Esc on Shelf A when Detail View is expanded collapses Detail View first without closing Shelf A or B
        ctrlA.setDetailExpanded(true, animated: false)
        #expect(ctrlA.isDetailExpanded == true)
        ctrlA.panel.cancelOperation(nil)
        #expect(ctrlA.isDetailExpanded == false)
        #expect(coordinator.shelfManager.stores.count == 2)

        // 2. Esc on Shelf A when Command Bar is open dismisses Command Bar only
        ctrlA.dropView.openCommandBar()
        #expect(ctrlA.dropView.commandBar.isShown == true)
        ctrlA.panel.cancelOperation(nil)
        #expect(ctrlA.dropView.commandBar.isShown == false)
        #expect(coordinator.shelfManager.stores.count == 2)

        // 3. When an NSTextView field editor is firstResponder, Esc/Space/Tab/Delete/Cmd+V do NOT affect the shelf!
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 22))
        ctrlA.panel.contentView?.addSubview(textView)
        #expect(ctrlA.panel.makeFirstResponder(textView) == true)
        #expect(ctrlA.panel.firstResponder === textView)

        let makeKey = { (keyCode: UInt16, chars: String, mods: NSEvent.ModifierFlags) -> NSEvent in
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: ctrlA.panel.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            )!
        }

        // Space, Tab, Delete, Cmd+V should all be ignored by shelf shortcuts while editing text
        ctrlA.panel.keyDown(with: makeKey(49, " ", []))
        #expect(ctrlA.quickLookCoordinator.isPreviewActive == false)
        ctrlA.panel.keyDown(with: makeKey(48, "\t", []))
        #expect(ctrlA.isDetailExpanded == false)
        ctrlA.panel.keyDown(with: makeKey(51, "\u{7F}", []))
        #expect(storeA.items.count == 1)

        // Esc ends editing ONLY, keeping Shelf A and Shelf B open!
        ctrlA.panel.cancelOperation(nil)
        #expect(coordinator.shelfManager.stores.count == 2)
        #expect(ctrlA.isPresented == true)
        textView.removeFromSuperview()

        // 4. Esc on compact Shelf A now closes ONLY Shelf A; Shelf B remains open!
        ctrlA.panel.cancelOperation(nil)
        #expect(coordinator.shelfManager.store(for: storeA.id) == nil)
        #expect(coordinator.shelfManager.store(for: storeB.id) != nil)
        #expect(ctrlB.isPresented == true)
    }

    @Test("P0-12: Post-close refreshItems and drag/toast mutations are cleanly suppressed")
    func postCloseMutationsDoNotResurrectUI() throws {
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
        let dropView = ctrl.dropView

        _ = store.append(payloads: [.text(TextPayload(plainText: "Only item"))])
        dropView.refreshItems()

        // Removing the last item closes the unpinned shelf
        dropView.handleDragOutCompletion(for: [store.items[0].id], operation: .move)
        #expect(ctrl.isPresented == false)
        #expect(ctrl.panel.contentView == nil)

        // Subsequent calls on the detached dropView must be safe no-ops
        dropView.refreshItems()
        dropView.showValidationError("Should not show after close")
        #expect(dropView.lastValidationError == nil)
        #expect(dropView.toastBanner.isShowing == false)
    }

    @Test("Wave 3 QA: autoDismissEmptyShelf == false keeps shake shelf open past grace timeout and hides empty chevron")
    func autoDismissEmptyShelfDisabledAndEmptyTitlePolish() throws {
        ensureTestAppInitialized()
        let shelfConfig = ShelfConfiguration(
            autoDismissEmptyShelf: false,
            emptyShakeGraceDuration: 0.05,
            isHeadlessTesting: true
        )
        let coordinator = AppCoordinator(shelfConfiguration: shelfConfig)
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = coordinator.shelfManager.openShelf(
            reason: .shake,
            cursorLocation: CGPoint(x: 420, y: 420),
            visibleFrame: visible
        )
        let ctrl = try #require(coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController)

        // Empty shelf shows "Empty Shelf" (not duplicated "Drop files here") and hides expand chevron
        #expect(ctrl.dropView.titleButton.titleText == "Empty Shelf")
        #expect(ctrl.dropView.titleButton.showsExpandChevron == false)

        // Drain well past emptyShakeGraceDuration (0.05s) -> shelf MUST remain open
        drainMainRunLoop(for: 0.16)
        #expect(coordinator.shelfManager.stores.count == 1)
        #expect(ctrl.isPresented == true)

        // Adding an item restores the expand chevron and item count/title
        _ = store.append(payloads: [.text(TextPayload(plainText: "Kept open"))])
        ctrl.handleDropViewUpdate()
        #expect(ctrl.dropView.titleButton.showsExpandChevron == true)
        #expect(ctrl.dropView.titleButton.titleText != "Empty Shelf")
    }
}
