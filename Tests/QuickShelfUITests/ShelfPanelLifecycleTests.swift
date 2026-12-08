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
}
