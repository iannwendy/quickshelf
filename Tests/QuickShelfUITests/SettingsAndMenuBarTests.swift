import AppKit
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("Settings, MenuBar, and AppCoordinator Integration Tests", .serialized)
@MainActor
struct SettingsAndMenuBarTests {
    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "com.quickshelf.tests.settings-menubar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    private func assertNoAmbiguousLayout(in view: NSView, context: String) {
        #expect(view.hasAmbiguousLayout == false, "Ambiguous layout detected in \(context): \(type(of: view))")
        for subview in view.subviews {
            assertNoAmbiguousLayout(in: subview, context: "\(context) > \(type(of: subview))")
        }
    }

    @Test("SettingsWindowController builds all 5 tabs headlessly with zero ambiguous layout in Light & Dark modes")
    func settingsWindowAllFiveTabsAndLayoutAudit() {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        let hotkeys = GlobalHotkeyManager(isHeadless: true)
        let controller = SettingsWindowController(
            settingsStore: settingsStore,
            historyStore: historyStore,
            hotkeyManager: hotkeys,
            isHeadless: true
        )
        defer { controller.close() }

        controller.show(tab: .general)
        #expect(controller.window?.isVisible == false)
        #expect(controller.selectedTab == .general)

        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        for tab in SettingsWindowController.Tab.allCases {
            controller.selectTab(tab)
            #expect(controller.selectedTab == tab)
            #expect(controller.window?.title == tab.title)

            for appearanceName in appearances {
                let tabView = controller.contentViewForTab(tab)
                tabView.appearance = NSAppearance(named: appearanceName)
                tabView.layoutSubtreeIfNeeded()
                assertNoAmbiguousLayout(in: tabView, context: "Settings.\(tab.rawValue) (\(appearanceName.rawValue))")
            }
        }
    }

    @Test("Settings tabs mutate ShelfSettingsStore and preserve Pinned Shelves on Clear Recent")
    func settingsTabsMutateStoreAndHistory() throws {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)

        let recentSnap = ShelfSnapshot(
            title: "Recent Notes",
            color: .blue,
            isPinned: false,
            items: [ShelfItemSnapshot(kind: .text, plainText: "Hello recent")]
        )
        let pinnedSnap = ShelfSnapshot(
            title: "Pinned Assets",
            color: .purple,
            isPinned: true,
            items: [ShelfItemSnapshot(kind: .text, plainText: "Keep pinned")]
        )
        historyStore.recordClosedShelf(recentSnap)
        historyStore.upsertPinnedShelf(pinnedSnap)

        let generalTab = GeneralSettingsTab(settingsStore: settingsStore, historyStore: historyStore, isHeadless: true)
        _ = generalTab.view
        generalTab.keepOpenCheckbox.state = .off
        generalTab.keepOpenCheckbox.performClick(nil)
        #expect(settingsStore.settings.keepShelfOpenAfterDrag == true)

        generalTab.alwaysCopyCheckbox.state = .off
        generalTab.alwaysCopyCheckbox.performClick(nil)
        #expect(settingsStore.settings.alwaysCopyFiles == true)

        generalTab.clearRecentButton.performClick(nil)
        #expect(historyStore.recentShelves.isEmpty)
        #expect(historyStore.pinnedShelves.count == 1)
        #expect(historyStore.pinnedShelves[0].id == pinnedSnap.id)

        // Triggers tab bindings
        let triggersTab = TriggersSettingsTab(settingsStore: settingsStore, isHeadless: true)
        _ = triggersTab.view
        triggersTab.sensitivityControl.selectedSegment = 2 // .high
        triggersTab.sensitivityControl.sendAction(triggersTab.sensitivityControl.action, to: triggersTab.sensitivityControl.target)
        #expect(settingsStore.settings.shakeSensitivity == .high)

        triggersTab.modifierPopup.selectItem(at: 1) // .option
        triggersTab.modifierPopup.sendAction(triggersTab.modifierPopup.action, to: triggersTab.modifierPopup.target)
        #expect(settingsStore.settings.modifierTrigger == .option)

        // Appearance tab bindings
        let appearanceTab = AppearanceSettingsTab(
            settingsStore: settingsStore,
            preferencesDefaults: defaults,
            isHeadless: true
        )
        _ = appearanceTab.view
        appearanceTab.colorSwatchBar.onSelectColor?(.orange)
        #expect(settingsStore.settings.defaultShelfColor == .orange)

        appearanceTab.detailLayoutControl.selectedSegment = 1 // .list
        appearanceTab.detailLayoutControl.sendAction(appearanceTab.detailLayoutControl.action, to: appearanceTab.detailLayoutControl.target)
        #expect(settingsStore.settings.defaultDetailLayout == .list)

        // Ignored Apps tab add & remove
        let ignoredTab = IgnoredAppsSettingsTab(settingsStore: settingsStore, isHeadless: true)
        _ = ignoredTab.view
        ignoredTab.addBundleIdentifier("com.example.CustomCAD")
        #expect(settingsStore.settings.ignoredBundleIdentifiers.contains("com.example.CustomCAD"))
        ignoredTab.removeBundleIdentifier("com.example.CustomCAD")
        #expect(!settingsStore.settings.ignoredBundleIdentifiers.contains("com.example.CustomCAD"))

        // Shortcuts tab Sequoia Option-only warning detection
        let hotkeys = GlobalHotkeyManager(isHeadless: true)
        let shortcutsTab = ShortcutsSettingsTab(settingsStore: settingsStore, hotkeyManager: hotkeys, isHeadless: true)
        _ = shortcutsTab.view
        let riskyBinding = HotkeyBinding(keyCode: 49, modifiers: HotkeyBinding.optionKeyMask, isEnabled: true)
        #expect(riskyBinding.isSequoiaOptionOnlyRisk == true)
        shortcutsTab.applyRecordedBinding(riskyBinding, for: .newEmptyShelf)
        #expect(settingsStore.settings.hotkeys[.newEmptyShelf] == riskyBinding)

        // Reset defaults via General tab
        generalTab.resetDefaultsButton.performClick(nil)
        #expect(settingsStore.settings == ShelfSettings())
    }

    @Test("MenuBarController dynamically refreshes Pinned & Recent shelves in menuWillOpen and preserves Pinned on Clear Recent")
    func menuBarDynamicRefreshAndPinnedRecent() throws {
        ensureTestAppInitialized()
        @MainActor
        final class MenuState {
            var pinned: [ShelfSnapshot] = []
            var recent: [ShelfSnapshot] = []
            var clipboardAvailable = false
            var reopenedRecentID: ShelfID?
            var openedPinnedID: ShelfID?
            var unpinnedID: ShelfID?
            var clearedRecentCount = 0
        }
        let state = MenuState()

        let menuBar = MenuBarController(
            onNewShelf: {},
            onNewClipboardShelf: {},
            onCloseAll: {},
            onToggleShake: { _ in },
            onToggleShiftTrigger: { _ in },
            onQuit: {},
            onReopenRecentShelf: { state.reopenedRecentID = $0.id },
            onOpenPinnedShelf: { state.openedPinnedID = $0.id },
            onUnpinShelf: { state.unpinnedID = $0 },
            onClearRecentShelves: {
                state.clearedRecentCount += 1
                state.recent.removeAll()
            },
            pinnedShelvesProvider: { state.pinned },
            recentShelvesProvider: { state.recent },
            clipboardAvailableProvider: { state.clipboardAvailable },
            isHeadless: true
        )
        defer { menuBar.teardown() }

        // Headless safety: MUST NOT create a live NSStatusItem
        #expect(menuBar.isStatusItemInstalled == false)

        // Initial menuWillOpen with empty history & unavailable clipboard
        menuBar.menuWillOpen(menuBar.menu)
        let clipboardItem1 = try #require(menuBar.menu.items.first { $0.title == "New Shelf from Clipboard" })
        #expect(clipboardItem1.isEnabled == false)
        #expect(!menuBar.menu.items.contains { $0.title == "Pinned Shelves" })

        // Now populate pinned + 12 recent shelves (should cap display to 10) and enable clipboard
        let pinnedSnap = ShelfSnapshot(
            title: "Design Kit",
            color: .green,
            isPinned: true,
            items: [ShelfItemSnapshot(kind: .text, plainText: "Brand colors")]
        )
        state.pinned = [pinnedSnap]
        state.recent = (0..<12).map { idx in
            ShelfSnapshot(
                title: "Recent \(idx)",
                color: .blue,
                isPinned: false,
                items: [ShelfItemSnapshot(kind: .text, plainText: "Item \(idx)")]
            )
        }
        state.clipboardAvailable = true

        menuBar.menuWillOpen(menuBar.menu)
        let clipboardItem2 = try #require(menuBar.menu.items.first { $0.title == "New Shelf from Clipboard" })
        #expect(clipboardItem2.isEnabled == true)
        #expect(menuBar.menu.items.contains { $0.title == "Pinned Shelves" })

        let pinnedMenuItem = try #require(menuBar.menu.items.first { $0.title.hasPrefix("Design Kit") })
        let pinnedSubmenu = try #require(pinnedMenuItem.submenu)
        let openPinnedItem = try #require(pinnedSubmenu.items.first { $0.title == "Open Shelf" })
        _ = openPinnedItem.target?.perform(openPinnedItem.action, with: openPinnedItem)
        #expect(state.openedPinnedID == pinnedSnap.id)

        let unpinItem = try #require(pinnedSubmenu.items.first { $0.title == "Unpin Shelf" })
        _ = unpinItem.target?.perform(unpinItem.action, with: unpinItem)
        #expect(state.unpinnedID == pinnedSnap.id)

        let recentRoot = try #require(menuBar.menu.items.first { $0.title == "Recent Shelves" })
        let recentSubmenu = try #require(recentRoot.submenu)
        // 10 recent entries + separator + Clear Recent Shelves = 12 items
        let recentEntryItems = recentSubmenu.items.filter { $0.title.hasPrefix("Recent ") }
        #expect(recentEntryItems.count == 10)

        let firstRecentItem = try #require(recentEntryItems.first)
        _ = firstRecentItem.target?.perform(firstRecentItem.action, with: firstRecentItem)
        #expect(state.reopenedRecentID == state.recent[0].id)

        let clearRecentItem = try #require(recentSubmenu.items.first { $0.title == "Clear Recent Shelves" })
        _ = clearRecentItem.target?.perform(clearRecentItem.action, with: clearRecentItem)
        #expect(state.clearedRecentCount == 1)
        #expect(state.recent.isEmpty)
        #expect(state.pinned.count == 1) // Pinned preserved!
    }

    @Test("StatusBarDropOverlayView accepts files/text/URLs/images and respects menuBarDropEnabled toggle")
    func menuBarDropOverlayReceivesPayloads() {
        ensureTestAppInitialized()
        var droppedPayloads: [ShelfItemPayload] = []
        var highlightStates: [Bool] = []

        let overlay = StatusBarDropOverlayView(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
        overlay.onHighlightChanged = { highlightStates.append($0) }
        overlay.onDropPayloads = { payloads, _, _ in
            droppedPayloads.append(contentsOf: payloads)
        }

        // Verify NSFilePromiseReceiver types are registered
        let registeredSet = Set(overlay.registeredDraggedTypes)
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            #expect(registeredSet.contains(NSPasteboard.PasteboardType(promiseType)))
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("Dropped onto menu bar icon", forType: .string)

        let dragInfo = TestDraggingInfo(draggingPasteboard: pb)
        #expect(overlay.draggingEntered(dragInfo) == .copy)
        #expect(highlightStates.last == true)
        #expect(overlay.performDragOperation(dragInfo) == true)
        #expect(droppedPayloads.count == 1)
        #expect(highlightStates.last == false)

        // When disabled, draggingEntered must reject
        overlay.isDropEnabled = false
        #expect(overlay.draggingEntered(dragInfo) == [])
    }

    @Test("AppCoordinator wires hidden Edit menu, settings, history, screen unplug clamping, and wake recovery")
    func coordinatorWiringAndRecovery() throws {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        let coordinator = AppCoordinator(
            shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true),
            settingsStore: settingsStore,
            historyStore: historyStore
        )
        coordinator.start(installMenuBar: true, startShakeMonitor: false)
        defer { coordinator.stop() }

        // P0-11: Verify hidden Edit menu exposes standard Cmd+X/C/V/A/Z shortcuts
        let mainMenu = coordinator.makeMinimalMainMenu()
        let editMenu = try #require(mainMenu.items.compactMap(\.submenu).first { $0.title == "Edit" })
        let keyEquivalents = Set(editMenu.items.map(\.keyEquivalent))
        #expect(keyEquivalents.contains("x"))
        #expect(keyEquivalents.contains("c"))
        #expect(keyEquivalents.contains("v"))
        #expect(keyEquivalents.contains("a"))
        #expect(keyEquivalents.contains("z"))

        // Wiring check: Notch + Hotkeys + MenuBar created headlessly without visible status item
        #expect(coordinator.notchController != nil)
        #expect(coordinator.hotkeyManager != nil)
        #expect(coordinator.menuBar != nil)
        #expect(coordinator.menuBar?.isStatusItemInstalled == false)

        // Open shelf, populate, close -> recorded in Recent Shelves -> reopen restores it
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        pb.setString("Coordinator history roundtrip", forType: .string)

        let opened = try #require(coordinator.openShelfFromClipboard(
            pasteboard: pb,
            cursorLocation: CGPoint(x: 3200, y: 500),
            visibleFrame: CGRect(x: 2000, y: 0, width: 1920, height: 1080)
        ))
        #expect(opened.items.count == 1)

        // P1-03: Simulate external display unplug -> shelf at x~3200 re-clamps inside 1440x900 display
        let survivingFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        coordinator.handleScreenParametersDidChange(overrideSafeFrames: [survivingFrame])
        let clampedFrame = try #require(coordinator.shelfManager.presenter(for: opened.id)?.currentFrame)
        #expect(survivingFrame.contains(clampedFrame))

        // Toggle hide/show all shelves
        coordinator.toggleAllShelvesVisibility()
        #expect(coordinator.areShelvesHidden == true)
        coordinator.toggleAllShelvesVisibility()
        #expect(coordinator.areShelvesHidden == false)

        // Wake recovery resets state cleanly without crashing
        coordinator.handleSystemWake()

        // Close shelf -> recorded into history -> reopen restores item
        coordinator.shelfManager.closeShelf(id: opened.id)
        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(historyStore.recentShelves.count == 1)

        let restored = try #require(coordinator.reopenLastClosedShelf(
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: survivingFrame
        ))
        #expect(restored.items.count == 1)
        #expect(coordinator.shelfManager.stores.count == 1)

        // Settings update propagates live to Notch & History
        settingsStore.update {
            $0.notchDropEnabled = false
            $0.recentShelvesLimit = 5
        }
        #expect(coordinator.notchController?.isEnabled == false)
        #expect(historyStore.maxRecentCount == 5)
    }

    @Test("QA P0: Disabling Shake keeps MouseShakeMonitor active for Modifier-Drag & Notch Drop")
    func shakeDisabledKeepsModifierAndNotchActive() {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        let coordinator = AppCoordinator(
            shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true),
            settingsStore: settingsStore,
            historyStore: historyStore
        )
        // MouseShakeMonitor.start() is headless-safe (installs zero live NSEvent monitors)
        coordinator.start(installMenuBar: true, startShakeMonitor: true)
        defer { coordinator.stop() }

        #expect(coordinator.monitor?.isEnabled == true)
        #expect(coordinator.monitor?.isShakeSampleEnabled == true)

        // Disable Shake while Shift modifier & Notch drop remain enabled
        settingsStore.update { $0.shakeEnabled = false }
        #expect(coordinator.monitor?.isEnabled == true)
        #expect(coordinator.monitor?.isShakeSampleEnabled == false)

        // Shake samples must be ignored when shakeEnabled == false
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let points: [CGPoint] = [
            CGPoint(x: 400, y: 400),
            CGPoint(x: 520, y: 400),
            CGPoint(x: 390, y: 404),
            CGPoint(x: 525, y: 402),
            CGPoint(x: 395, y: 400)
        ]
        for (idx, pt) in points.enumerated() {
            coordinator.handleShakeSample(
                ShakeSample(location: pt, timestamp: 10.0 + Double(idx) * 0.035, isLeftButtonDown: true, isDragActive: true),
                visibleFrame: visible
            )
        }
        #expect(coordinator.shelfManager.stores.isEmpty)

        // Modifier trigger still spawns a shelf
        coordinator.handleModifierDragTrigger(at: CGPoint(x: 500, y: 500), visibleFrame: visible)
        #expect(coordinator.shelfManager.stores.count == 1)

        // Disabling Shake + Modifier + Notch disables monitor cleanly
        settingsStore.update {
            $0.shakeEnabled = false
            $0.modifierTrigger = .off
            $0.notchDropEnabled = false
        }
        #expect(coordinator.monitor?.isEnabled == false)
    }

    @Test("QA P0/P1: Live FileAvailabilityMonitor syncs on open-shelf drops and pinned shelf reopen never duplicates")
    func liveFileMonitorAndPinnedReopenNoDuplicates() throws {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickshelf-livewatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let sampleFile = tempDir.appendingPathComponent("watched.txt")
        try Data("live watch".utf8).write(to: sampleFile)

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        let coordinator = AppCoordinator(
            shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true),
            settingsStore: settingsStore,
            historyStore: historyStore
        )
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: visible
        )
        #expect(coordinator.fileMonitor.activeFileDescriptorCount == 0)

        // Dropping a file onto an open shelf fires onShelfStoreChanged -> live FileAvailabilityMonitor watches parent dir
        _ = store.append(payloads: [.file(PasteboardCodec.makeFilePayload(url: sampleFile))])
        #expect(coordinator.fileMonitor.activeFileDescriptorCount == 1)

        // Pinning records into historyStore.pinnedShelves
        store.setPinned(true)
        #expect(historyStore.pinnedShelves.count == 1)
        let pinnedSnapshot = try #require(historyStore.pinnedShelves.first)
        #expect(pinnedSnapshot.id == store.id)

        // Reopening an ALREADY-OPEN pinned shelf reveals it without creating a duplicate shelf or duplicate pinned entry
        let revealed = coordinator.openOrRevealPinnedSnapshot(pinnedSnapshot, cursorLocation: CGPoint(x: 450, y: 450), visibleFrame: visible)
        #expect(revealed.store.id == store.id)
        #expect(coordinator.shelfManager.stores.count == 1)
        #expect(historyStore.pinnedShelves.count == 1)

        // Close and reopen pinned shelf -> preserves snapshot.id, zero duplicates in pinnedShelves
        coordinator.shelfManager.closeShelf(id: store.id)
        #expect(coordinator.shelfManager.stores.isEmpty)
        #expect(coordinator.fileMonitor.activeFileDescriptorCount == 0)

        let reopened = coordinator.openOrRevealPinnedSnapshot(pinnedSnapshot, cursorLocation: CGPoint(x: 450, y: 450), visibleFrame: visible)
        #expect(reopened.store.id == pinnedSnapshot.id)
        #expect(coordinator.shelfManager.stores.count == 1)
        #expect(historyStore.pinnedShelves.count == 1)

        // Unpinning via store.setPinned(false) removes it from historyStore.pinnedShelves immediately
        reopened.store.setPinned(false)
        #expect(historyStore.pinnedShelves.isEmpty)
    }

    @Test("QA P1: StatusBarDropOverlayView rejects internal shelf drags, registers extra image types, and prefers file promises over URLs")
    func menuBarDropOverlayHardening() {
        ensureTestAppInitialized()
        @MainActor
        final class DummyShelfSource: ShelfDraggingSource {
            let sourceShelfID = UUID()
        }

        @MainActor
        final class DropRecorder {
            var payloadsCount = 0
            var promisesCount = 0
        }
        let recorder = DropRecorder()
        let overlay = StatusBarDropOverlayView(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
        overlay.onDropPayloads = { payloads, _, _ in recorder.payloadsCount += payloads.count }
        overlay.onDropPromises = { receivers, _, _ in recorder.promisesCount += receivers.count }

        let registered = Set(overlay.registeredDraggedTypes)
        #expect(registered.contains(NSPasteboard.PasteboardType("public.jpeg")))
        #expect(registered.contains(NSPasteboard.PasteboardType("public.heic")))
        #expect(registered.contains(NSPasteboard.PasteboardType("org.webmproject.webp")))
        #expect(registered.contains(NSPasteboard.PasteboardType("com.compuserve.gif")))

        // Internal drag via ShelfDraggingSource must be rejected
        let pb1 = NSPasteboard.withUniqueName()
        defer { pb1.releaseGlobally() }
        pb1.clearContents()
        pb1.setString("From shelf", forType: .string)
        let internalBySource = TestDraggingInfo(draggingPasteboard: pb1, draggingSource: DummyShelfSource())
        #expect(overlay.draggingEntered(internalBySource) == [])
        #expect(overlay.performDragOperation(internalBySource) == false)

        // Internal drag via internalSourceShelfType pasteboard tag must be rejected
        let pb2 = NSPasteboard.withUniqueName()
        defer { pb2.releaseGlobally() }
        pb2.clearContents()
        let taggedItem = NSPasteboardItem()
        taggedItem.setString("Tagged from shelf", forType: .string)
        taggedItem.setString(UUID().uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
        pb2.writeObjects([taggedItem])
        let internalByTag = TestDraggingInfo(draggingPasteboard: pb2)
        #expect(overlay.draggingEntered(internalByTag) == [])
        #expect(overlay.performDragOperation(internalByTag) == false)

        // Promise priority: when pasteboard carries NSFilePromiseProvider (no direct disk .file) + URL, promise wins
        let pbPromise = NSPasteboard.withUniqueName()
        defer { pbPromise.releaseGlobally() }
        pbPromise.clearContents()
        let promiseProvider = NSFilePromiseProvider(fileType: "public.png", delegate: TestNoOpPromiseDelegate.shared)
        let urlItem = NSPasteboardItem()
        urlItem.setString("https://example.com/photo", forType: .URL)
        pbPromise.writeObjects([promiseProvider, urlItem])
        let promiseDrag = TestDraggingInfo(draggingPasteboard: pbPromise)
        #expect(overlay.draggingEntered(promiseDrag) == .copy)
        #expect(overlay.performDragOperation(promiseDrag) == true)
        #expect(recorder.promisesCount == 1)
        #expect(recorder.payloadsCount == 0)
    }

    @Test("QA P1: SettingsWindowController stops active ShortcutRecorderButton on close and wires Reduce Animations to ShelfMotion")
    func settingsCloseStopsShortcutRecordingAndReduceAnimationsSync() throws {
        ensureTestAppInitialized()
        let (defaults, suiteName) = makeIsolatedDefaults()
        defer {
            ShelfMotion.userReduceAnimations = false
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let settingsStore = ShelfSettingsStore(userDefaults: defaults)
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        let hotkeys = GlobalHotkeyManager(isHeadless: true)
        let controller = SettingsWindowController(
            settingsStore: settingsStore,
            historyStore: historyStore,
            hotkeyManager: hotkeys,
            preferencesDefaults: defaults,
            isHeadless: true
        )
        defer { controller.close() }

        // Start recording on Shortcuts tab, then simulate windowWillClose -> recording stops cleanly
        controller.selectTab(.shortcuts)
        let shortcutsView = controller.contentViewForTab(.shortcuts)
        func findFirstRecorder(in view: NSView) -> ShortcutRecorderButton? {
            if let btn = view as? ShortcutRecorderButton { return btn }
            for sub in view.subviews {
                if let found = findFirstRecorder(in: sub) { return found }
            }
            return nil
        }
        let recorder = try #require(findFirstRecorder(in: shortcutsView))
        recorder.startRecording()
        #expect(recorder.isRecording == true)

        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        #expect(recorder.isRecording == false)

        // Switching tabs while recording also stops recording
        recorder.startRecording()
        #expect(recorder.isRecording == true)
        controller.selectTab(.appearance)
        #expect(recorder.isRecording == false)

        // Appearance tab Reduce animations checkbox updates ShelfMotion.userReduceAnimations
        let appearanceTab = AppearanceSettingsTab(
            settingsStore: settingsStore,
            preferencesDefaults: defaults,
            isHeadless: true
        )
        _ = appearanceTab.view
        appearanceTab.reduceAnimationsCheckbox.state = .off
        appearanceTab.reduceAnimationsCheckbox.performClick(nil)
        #expect(ShelfMotion.userReduceAnimations == true)
        #expect(ShelfMotion.reduceMotion == true)

        // Reset Defaults in General tab resets Reduce animations override too
        let generalTab = GeneralSettingsTab(
            settingsStore: settingsStore,
            historyStore: historyStore,
            preferencesDefaults: defaults,
            isHeadless: true
        )
        _ = generalTab.view
        generalTab.resetDefaultsButton.performClick(nil)
        #expect(ShelfMotion.userReduceAnimations == false)
    }
}

private final class TestNoOpPromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = TestNoOpPromiseDelegate()

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "promise.png"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        completionHandler(nil)
    }
}
