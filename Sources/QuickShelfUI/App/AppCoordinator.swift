import AppKit
import QuickShelfCore

@MainActor
public final class AppCoordinator: ShelfPresenterFactory {
    public private(set) var configuration: ShelfConfiguration
    public let shakeDetector: ShakeDetector
    public let shelfManager: ShelfManager
    public let settingsStore: ShelfSettingsStore
    public let historyStore: ShelfHistoryStore
    public let fileMonitor: FileAvailabilityMonitor

    public private(set) var monitor: MouseShakeMonitor?
    public private(set) var menuBar: MenuBarController?
    public private(set) var hotkeyManager: GlobalHotkeyManager?
    public private(set) var notchController: NotchDropController?
    public private(set) var settingsWindowController: SettingsWindowController?
    public private(set) var areShelvesHidden: Bool = false

    private let isHeadless: Bool
    private let hasExplicitShelfConfiguration: Bool
    private let preferencesDefaults: UserDefaults
    private var screenObserverToken: NSObjectProtocol?
    private var wakeObserverToken: NSObjectProtocol?
    private var sessionActiveObserverToken: NSObjectProtocol?
    private lazy var menuTarget = CoordinatorMainMenuTarget(coordinator: self)

    public init(
        shakeConfiguration: ShakeConfiguration? = nil,
        shelfConfiguration: ShelfConfiguration? = nil,
        settingsStore: ShelfSettingsStore? = nil,
        historyStore: ShelfHistoryStore? = nil
    ) {
        let effectiveHeadless = (shelfConfiguration?.isHeadlessTesting == true)
            || HeadlessRuntime.isHeadless(configuration: shelfConfiguration)
            || NSApplication.shared.activationPolicy() == .prohibited
        self.isHeadless = effectiveHeadless
        self.hasExplicitShelfConfiguration = (shelfConfiguration != nil)

        let resolvedSettingsStore: ShelfSettingsStore
        let resolvedPreferencesDefaults: UserDefaults
        if let settingsStore {
            resolvedSettingsStore = settingsStore
            if effectiveHeadless {
                let suiteName = "com.quickshelf.coordinator.prefs.\(UUID().uuidString)"
                resolvedPreferencesDefaults = UserDefaults(suiteName: suiteName) ?? .standard
            } else {
                resolvedPreferencesDefaults = .standard
            }
        } else if effectiveHeadless {
            let suiteName = "com.quickshelf.coordinator.headless.\(UUID().uuidString)"
            let ephemeralDefaults = UserDefaults(suiteName: suiteName) ?? .standard
            resolvedSettingsStore = ShelfSettingsStore(userDefaults: ephemeralDefaults)
            resolvedPreferencesDefaults = ephemeralDefaults
        } else {
            resolvedSettingsStore = ShelfSettingsStore()
            resolvedPreferencesDefaults = .standard
        }
        self.preferencesDefaults = resolvedPreferencesDefaults

        let resolvedHistoryStore = historyStore
            ?? ShelfHistoryStore(
                storageURL: nil,
                maxRecentCount: resolvedSettingsStore.settings.recentShelvesLimit
            )

        let resolvedShakeConfig = shakeConfiguration ?? resolvedSettingsStore.settings.makeShakeConfiguration()
        let resolvedShelfConfig = shelfConfiguration
            ?? resolvedSettingsStore.settings.makeShelfConfiguration(isHeadlessTesting: effectiveHeadless)

        let factoryProxy = CoordinatorPresenterFactoryProxy()
        self.settingsStore = resolvedSettingsStore
        self.historyStore = resolvedHistoryStore
        self.fileMonitor = FileAvailabilityMonitor()
        self.configuration = resolvedShelfConfig
        self.shakeDetector = ShakeDetector(configuration: resolvedShakeConfig)
        self.shelfManager = ShelfManager(configuration: resolvedShelfConfig, presenterFactory: factoryProxy)
        factoryProxy.owner = self
    }

    public func start(installMenuBar: Bool = true, startShakeMonitor: Bool = true) {
        let settings = settingsStore.settings
        ShelfFeedback.hapticsEnabled = settings.hapticFeedbackEnabled
        ShelfFeedback.soundsEnabled = settings.soundEffectsEnabled
        ShelfMotion.userReduceAnimations = preferencesDefaults.bool(forKey: AppearanceSettingsTab.reduceAnimationsDefaultsKey)

        if !isHeadless {
            installMinimalMainMenuIfNeeded()
        }

        settingsStore.onChange = { [weak self] updated in
            self?.applySettings(updated)
        }

        shelfManager.onShelvesCountChanged = { [weak self] count in
            guard let self else { return }
            self.menuBar?.updateActiveShelfCount(count)
            self.syncWatchedFiles()
            self.syncPinnedShelvesHistory()
            if count == 0 {
                self.areShelvesHidden = false
            }
        }

        shelfManager.onShelfStoreChanged = { [weak self] store in
            guard let self else { return }
            self.syncWatchedFiles()
            self.syncPinnedHistory(for: store)
        }

        shelfManager.onShelfClosedWithSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.historyStore.recordClosedShelf(snapshot)
            if snapshot.isPinned {
                self.historyStore.upsertPinnedShelf(snapshot)
            }
        }

        fileMonitor.onDirectoryChanged = { [weak self] changedDirectory in
            self?.handleMonitoredDirectoryChanged(changedDirectory)
        }

        if notchController == nil {
            let notch = NotchDropController(isHeadless: isHeadless)
            notch.isEnabled = settings.notchDropEnabled
            notch.allowTopEdgeFallback = settings.topEdgeFallbackOnNonNotched
            notch.onDropPayloads = { [weak self] payloads, anchorPoint, visibleFrame in
                self?.handleExternalDropPayloads(
                    payloads,
                    reason: .notch,
                    anchorPoint: anchorPoint,
                    visibleFrame: visibleFrame
                )
            }
            notch.onDropFilePromises = { [weak self] receivers, anchorPoint, visibleFrame in
                self?.handleExternalDropPromises(
                    receivers,
                    reason: .notch,
                    anchorPoint: anchorPoint,
                    visibleFrame: visibleFrame
                )
            }
            notch.refreshScreens()
            self.notchController = notch
        }

        if hotkeyManager == nil {
            let hotkeys = GlobalHotkeyManager(isHeadless: isHeadless)
            hotkeys.onActionTriggered = { [weak self] action in
                self?.handleHotkeyAction(action)
            }
            _ = hotkeys.apply(bindings: settings.hotkeys)
            self.hotkeyManager = hotkeys
        }

        if installMenuBar && menuBar == nil {
            let controller = MenuBarController(
                onNewShelf: { [weak self] in
                    self?.openManualShelf()
                },
                onNewClipboardShelf: { [weak self] in
                    _ = self?.openShelfFromClipboard()
                },
                onCloseAll: { [weak self] in
                    self?.shelfManager.closeAllShelves()
                },
                onToggleShake: { [weak self] enabled in
                    self?.settingsStore.update { $0.shakeEnabled = enabled }
                    if !enabled {
                        self?.shakeDetector.reset()
                    }
                },
                onToggleShiftTrigger: { [weak self] enabled in
                    self?.settingsStore.update {
                        if enabled {
                            if $0.modifierTrigger == .off {
                                $0.modifierTrigger = .shift
                            }
                        } else {
                            $0.modifierTrigger = .off
                        }
                    }
                },
                onQuit: {
                    NSApplication.shared.terminate(nil)
                },
                onToggleNotchDrop: { [weak self] enabled in
                    self?.settingsStore.update { $0.notchDropEnabled = enabled }
                },
                onOpenSettings: { [weak self] in
                    self?.showSettings(tab: .general)
                },
                onReopenRecentShelf: { [weak self] snapshot in
                    _ = self?.reopenSnapshot(snapshot)
                },
                onOpenPinnedShelf: { [weak self] snapshot in
                    _ = self?.openOrRevealPinnedSnapshot(snapshot)
                },
                onDockPinnedShelf: { [weak self] snapshot in
                    self?.openAndDockPinnedSnapshot(snapshot)
                },
                onUnpinShelf: { [weak self] id in
                    self?.unpinShelf(id: id)
                },
                onClearRecentShelves: { [weak self] in
                    self?.historyStore.clearRecentShelves()
                },
                onHideShowAll: { [weak self] in
                    self?.toggleAllShelvesVisibility()
                },
                onDockAll: { [weak self] in
                    self?.dockAllShelves()
                },
                onDropPayloads: { [weak self] payloads, anchorPoint, visibleFrame in
                    self?.handleExternalDropPayloads(
                        payloads,
                        reason: .menuBar,
                        anchorPoint: anchorPoint,
                        visibleFrame: visibleFrame
                    )
                },
                onDropPromises: { [weak self] receivers, anchorPoint, visibleFrame in
                    self?.handleExternalDropPromises(
                        receivers,
                        reason: .menuBar,
                        anchorPoint: anchorPoint,
                        visibleFrame: visibleFrame
                    )
                },
                pinnedShelvesProvider: { [weak self] in
                    self?.currentPinnedSnapshots() ?? []
                },
                recentShelvesProvider: { [weak self] in
                    self?.historyStore.recentShelves ?? []
                },
                clipboardAvailableProvider: {
                    PasteboardCodec.hasSupportedContent(on: .general)
                },
                shelvesHiddenProvider: { [weak self] in
                    self?.areShelvesHidden ?? false
                },
                isHeadless: isHeadless,
                initialVisible: settings.showMenuBarIcon
            )
            controller.setShakeEnabled(settings.shakeEnabled)
            controller.setModifierTrigger(settings.modifierTrigger)
            controller.setNotchDropEnabled(settings.notchDropEnabled)
            controller.setMenuBarDropEnabled(settings.menuBarDropEnabled)
            controller.setVisible(settings.showMenuBarIcon)
            controller.updateActiveShelfCount(shelfManager.stores.count)
            self.menuBar = controller
        }

        if startShakeMonitor {
            if monitor == nil {
                let shakeMonitor = MouseShakeMonitor(
                    onSample: { [weak self] sample in
                        self?.handleShakeSample(sample)
                    },
                    onShiftDragTrigger: { [weak self] location in
                        self?.handleModifierDragTrigger(at: location)
                    }
                )
                shakeMonitor.isEnabled = shouldMonitorMouse(for: settings)
                shakeMonitor.isShakeSampleEnabled = settings.shakeEnabled
                shakeMonitor.modifierTrigger = settings.modifierTrigger
                shakeMonitor.ignoredBundleIdentifiers = Set(settings.ignoredBundleIdentifiers)
                shakeMonitor.ignoreFullScreenApps = settings.ignoreFullScreenApps
                shakeMonitor.onDragActivityChanged = { [weak self] isDragging in
                    self?.notchController?.setDragActive(isDragging)
                }
                self.monitor = shakeMonitor
            }
            monitor?.start()
        }

        installSystemObservers()

        if !isHeadless {
            Task {
                await TempDragFileCache.shared.sweepExpired()
                FilePromiseCache.shared.sweepExpired()
            }
        }
    }

    public func stop() {
        removeSystemObservers()

        settingsStore.onChange = nil
        shelfManager.onShelfStoreChanged = nil
        fileMonitor.onDirectoryChanged = nil
        fileMonitor.stopAll()

        monitor?.onDragActivityChanged = nil
        monitor?.stop()
        monitor = nil

        hotkeyManager?.onActionTriggered = nil
        hotkeyManager?.unregisterAll()
        hotkeyManager = nil

        notchController?.teardown()
        notchController = nil

        settingsWindowController?.close()
        settingsWindowController = nil

        shelfManager.closeAllShelves()
        menuBar?.teardown()
        menuBar = nil
        areShelvesHidden = false
    }

    public func makePresenter(for store: ShelfStore) -> any ShelfPresenter {
        ShelfWindowController(
            store: store,
            settingsProvider: { [weak self] in
                self?.settingsStore.settings ?? ShelfSettings()
            },
            onRequestNewShelf: { [weak self] in
                self?.openManualShelf()
            }
        )
    }

    // MARK: - Minimal Hidden Main Menu (P0-11 LSUIElement Edit Shortcuts)

    public func makeMinimalMainMenu() -> NSMenu {
        let mainMenu = NSMenu(title: "MainMenu")

        // App menu
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu(title: "QuickShelf")
        let settingsItem = NSMenuItem(
            title: "Settings…",
            action: #selector(CoordinatorMainMenuTarget.handleOpenSettings),
            keyEquivalent: ","
        )
        settingsItem.target = menuTarget
        appMenu.addItem(settingsItem)

        appMenu.addItem(.separator())

        let hideItem = NSMenuItem(
            title: "Hide QuickShelf",
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        appMenu.addItem(hideItem)

        // Guarded ⌘Q: only terminates when Settings window is key so hovering a floating shelf never quits unexpectedly
        let quitItem = NSMenuItem(
            title: "Quit QuickShelf",
            action: #selector(CoordinatorMainMenuTarget.handleGuardedQuit),
            keyEquivalent: "q"
        )
        quitItem.target = menuTarget
        appMenu.addItem(quitItem)

        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        // Edit menu (restores ⌘X/⌘C/⌘V/⌘A/⌘Z inside inline rename & Settings text fields under LSUIElement=true)
        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")

        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: ""))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        return mainMenu
    }

    private func installMinimalMainMenuIfNeeded() {
        NSApplication.shared.mainMenu = makeMinimalMainMenu()
    }

    // MARK: - Settings & Triggers

    public func showSettings(tab: SettingsWindowController.Tab = .general) {
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(
                settingsStore: settingsStore,
                historyStore: historyStore,
                hotkeyManager: hotkeyManager,
                preferencesDefaults: preferencesDefaults,
                isHeadless: isHeadless
            )
        }
        settingsWindowController?.show(tab: tab)
    }

    public func applySettings(_ settings: ShelfSettings) {
        shakeDetector.configuration = settings.makeShakeConfiguration()

        if !hasExplicitShelfConfiguration {
            let nextConfig = settings.makeShelfConfiguration(isHeadlessTesting: isHeadless)
            configuration = nextConfig
            shelfManager.updateConfiguration(nextConfig)
        } else {
            var patched = configuration
            patched.keepShelfOpenAfterDrag = settings.keepShelfOpenAfterDrag
            patched.autoRemoveOnSuccessfulDragOut = !settings.keepShelfOpenAfterDrag
            patched.alwaysCopyFiles = settings.alwaysCopyFiles
            patched.defaultColor = settings.defaultShelfColor
            patched.autoDismissEmptyShelf = settings.autoDismissEmptyShelf
            patched.emptyShakeGraceDuration = max(0.0, settings.emptyShelfDismissDelay)
            configuration = patched
            shelfManager.updateConfiguration(patched)
        }

        historyStore.maxRecentCount = settings.recentShelvesLimit

        monitor?.isEnabled = shouldMonitorMouse(for: settings)
        monitor?.isShakeSampleEnabled = settings.shakeEnabled
        monitor?.modifierTrigger = settings.modifierTrigger
        monitor?.ignoredBundleIdentifiers = Set(settings.ignoredBundleIdentifiers)
        monitor?.ignoreFullScreenApps = settings.ignoreFullScreenApps

        notchController?.isEnabled = settings.notchDropEnabled
        notchController?.allowTopEdgeFallback = settings.topEdgeFallbackOnNonNotched

        menuBar?.setShakeEnabled(settings.shakeEnabled)
        menuBar?.setModifierTrigger(settings.modifierTrigger)
        menuBar?.setNotchDropEnabled(settings.notchDropEnabled)
        menuBar?.setMenuBarDropEnabled(settings.menuBarDropEnabled)
        menuBar?.setVisible(settings.showMenuBarIcon)

        ShelfFeedback.hapticsEnabled = settings.hapticFeedbackEnabled
        ShelfFeedback.soundsEnabled = settings.soundEffectsEnabled
        ShelfMotion.userReduceAnimations = preferencesDefaults.bool(forKey: AppearanceSettingsTab.reduceAnimationsDefaultsKey)

        _ = hotkeyManager?.apply(bindings: settings.hotkeys)
        for id in shelfManager.orderedShelfIDs {
            shelfManager.presenter(for: id)?.updateForStoreChange()
        }
        settingsWindowController?.refreshAllTabs()
    }

    public func handleShakeSample(_ sample: ShakeSample, visibleFrame: CGRect? = nil) {
        guard settingsStore.settings.shakeEnabled else {
            return
        }
        guard case .triggered(let location, _, _) = shakeDetector.process(sample) else {
            return
        }
        let targetFrame = visibleFrame ?? resolvedVisibleFrame(near: location)
        shelfManager.openShelf(reason: .shake, cursorLocation: location, visibleFrame: targetFrame)
    }

    public func handleModifierDragTrigger(at location: CGPoint, visibleFrame: CGRect? = nil) {
        let targetFrame = visibleFrame ?? resolvedVisibleFrame(near: location)
        shakeDetector.reset()
        shelfManager.openShelf(reason: .shake, cursorLocation: location, visibleFrame: targetFrame)
    }

    public func openManualShelf() {
        openManualShelf(reason: .manual)
    }

    public func openManualShelf(reason: ShelfSpawnReason) {
        let cursor = NSEvent.mouseLocation
        let targetFrame = resolvedVisibleFrame(near: cursor)
        areShelvesHidden = false
        shelfManager.openShelf(reason: reason, cursorLocation: cursor, visibleFrame: targetFrame)
    }

    @discardableResult
    public func openShelfFromClipboard(
        pasteboard: NSPasteboard = .general,
        cursorLocation: CGPoint? = nil,
        visibleFrame: CGRect? = nil
    ) -> ShelfStore? {
        let payloads = PasteboardCodec.readPayloads(from: pasteboard)
        guard !payloads.isEmpty else {
            return nil
        }
        let cursor = cursorLocation ?? NSEvent.mouseLocation
        let targetFrame = visibleFrame ?? resolvedVisibleFrame(near: cursor)
        areShelvesHidden = false
        let store = shelfManager.openShelf(reason: .manual, cursorLocation: cursor, visibleFrame: targetFrame)
        _ = store.append(payloads: payloads)
        if let controller = shelfManager.presenter(for: store.id) as? ShelfWindowController {
            controller.handleDropViewUpdate()
        }
        syncWatchedFiles()
        return store
    }

    @discardableResult
    public func reopenSnapshot(
        _ snapshot: ShelfSnapshot,
        cursorLocation: CGPoint? = nil,
        visibleFrame: CGRect? = nil
    ) -> (store: ShelfStore, missingCount: Int) {
        // P1: If this shelf ID is already open (e.g. a pinned shelf), reveal/undock it instead of duplicating.
        if let existingStore = shelfManager.store(for: snapshot.id) {
            areShelvesHidden = false
            if let presenter = shelfManager.presenter(for: existingStore.id) {
                presenter.setHidden(false)
                if existingStore.dockEdge != nil {
                    presenter.undock(animated: !isHeadless)
                }
                presenter.updateForStoreChange()
            }
            return (existingStore, 0)
        }

        let cursor = cursorLocation ?? NSEvent.mouseLocation
        let targetFrame = visibleFrame ?? resolvedVisibleFrame(near: cursor)
        areShelvesHidden = false
        let result = shelfManager.openShelf(
            from: snapshot,
            cursorLocation: cursor,
            visibleFrame: targetFrame
        )
        if let controller = shelfManager.presenter(for: result.store.id) as? ShelfWindowController {
            controller.handleDropViewUpdate()
        }
        if result.missingCount > 0 {
            let plural = result.missingCount == 1 ? "file was" : "files were"
            shelfManager.presenter(for: result.store.id)?.flashValidationError(
                "\(result.missingCount) missing \(plural) skipped"
            )
        }
        syncWatchedFiles()
        syncPinnedShelvesHistory()
        return result
    }

    @discardableResult
    public func openOrRevealPinnedSnapshot(
        _ snapshot: ShelfSnapshot,
        cursorLocation: CGPoint? = nil,
        visibleFrame: CGRect? = nil
    ) -> (store: ShelfStore, missingCount: Int) {
        reopenSnapshot(snapshot, cursorLocation: cursorLocation, visibleFrame: visibleFrame)
    }

    @discardableResult
    public func reopenLastClosedShelf(
        cursorLocation: CGPoint? = nil,
        visibleFrame: CGRect? = nil
    ) -> ShelfStore? {
        guard let latest = historyStore.latestRecentShelf() else {
            return nil
        }
        return reopenSnapshot(latest, cursorLocation: cursorLocation, visibleFrame: visibleFrame).store
    }

    public func toggleAllShelvesVisibility() {
        guard !shelfManager.orderedShelfIDs.isEmpty else {
            areShelvesHidden = false
            return
        }
        areShelvesHidden.toggle()
        for id in shelfManager.orderedShelfIDs {
            shelfManager.presenter(for: id)?.setHidden(areShelvesHidden)
        }
    }

    public func dockAllShelves() {
        for id in shelfManager.orderedShelfIDs {
            guard let presenter = shelfManager.presenter(for: id) else { continue }
            let frame = presenter.currentFrame
            let screenFrame = resolvedVisibleFrame(near: CGPoint(x: frame.midX, y: frame.midY))
            let distLeft = abs(frame.minX - screenFrame.minX)
            let distRight = abs(screenFrame.maxX - frame.maxX)
            let targetEdge: ShelfDockEdge = (distLeft <= distRight) ? .left : .right
            presenter.dock(to: targetEdge, animated: !isHeadless)
        }
    }

    public func handleExternalDropPayloads(
        _ payloads: [ShelfItemPayload],
        reason: ShelfSpawnReason,
        anchorPoint: CGPoint,
        visibleFrame: CGRect
    ) {
        guard !payloads.isEmpty else { return }
        areShelvesHidden = false
        let store = shelfManager.openShelf(
            reason: reason,
            cursorLocation: anchorPoint,
            visibleFrame: visibleFrame
        )
        _ = store.append(payloads: payloads)
        if let controller = shelfManager.presenter(for: store.id) as? ShelfWindowController {
            controller.handleDropViewUpdate()
        }
        syncWatchedFiles()
    }

    public func handleExternalDropPromises(
        _ receivers: [NSFilePromiseReceiver],
        reason: ShelfSpawnReason,
        anchorPoint: CGPoint,
        visibleFrame: CGRect
    ) {
        guard !receivers.isEmpty else { return }
        areShelvesHidden = false
        let store = shelfManager.openShelf(
            reason: reason,
            cursorLocation: anchorPoint,
            visibleFrame: visibleFrame
        )
        let shelfID = store.id

        FilePromiseCache.shared.receivePromises(
            receivers,
            onFileReceived: { [weak self] result in
                guard let self,
                      let liveStore = self.shelfManager.store(for: shelfID),
                      liveStore.state != .closing else {
                    return
                }
                switch result {
                case .success(let filePayload):
                    _ = liveStore.append(payloads: [.file(filePayload)])
                    if let controller = self.shelfManager.presenter(for: shelfID) as? ShelfWindowController {
                        controller.handleDropViewUpdate()
                    }
                    self.syncWatchedFiles()
                case .failure(let error):
                    self.shelfManager.presenter(for: shelfID)?.flashValidationError(error.localizedDescription)
                }
            },
            onAllCompleted: { [weak self] in
                self?.syncWatchedFiles()
            }
        )
    }

    // MARK: - Display Plug/Unplug & Sleep/Wake Recovery (P1-03)

    public func safeVisibleFrames() -> [CGRect] {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        }
        return screens.map { screen in
            ShelfPositioner.safeVisibleFrame(
                for: screen.frame,
                visibleFrame: screen.visibleFrame,
                safeAreaTop: screen.safeAreaInsets.top
            )
        }
    }

    public func handleScreenParametersDidChange(overrideSafeFrames: [CGRect]? = nil) {
        let frames = overrideSafeFrames ?? safeVisibleFrames()
        for id in shelfManager.orderedShelfIDs {
            shelfManager.presenter(for: id)?.clampToAvailableScreens(frames)
        }
        notchController?.refreshScreens()
    }

    public func handleSystemWake() {
        monitor?.handleSystemWake()
        shakeDetector.reset()
        notchController?.setDragActive(false)
        notchController?.refreshScreens()

        for id in shelfManager.orderedShelfIDs {
            guard let store = shelfManager.store(for: id) else { continue }
            _ = store.revalidateFiles(removeMissing: false)
            shelfManager.presenter(for: id)?.updateForStoreChange()
        }
        syncWatchedFiles()
    }

    // MARK: - Private Helpers

    private func shouldMonitorMouse(for settings: ShelfSettings) -> Bool {
        settings.shakeEnabled || settings.modifierTrigger != .off || settings.notchDropEnabled
    }

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .newEmptyShelf:
            openManualShelf(reason: .hotkey)
        case .newClipboardShelf:
            _ = openShelfFromClipboard()
        case .reopenLastShelf:
            _ = reopenLastClosedShelf()
        case .toggleVisibilityAllShelves:
            toggleAllShelvesVisibility()
        }
    }

    private func openAndDockPinnedSnapshot(_ snapshot: ShelfSnapshot) {
        let storeID: ShelfID
        if let existing = shelfManager.store(for: snapshot.id) {
            areShelvesHidden = false
            shelfManager.presenter(for: existing.id)?.setHidden(false)
            storeID = existing.id
        } else {
            storeID = reopenSnapshot(snapshot).store.id
        }
        let frame = shelfManager.presenter(for: storeID)?.currentFrame ?? .zero
        let screenFrame = resolvedVisibleFrame(near: CGPoint(x: frame.midX, y: frame.midY))
        let edge: ShelfDockEdge = abs(frame.minX - screenFrame.minX) <= abs(screenFrame.maxX - frame.maxX) ? .left : .right
        shelfManager.presenter(for: storeID)?.dock(to: edge, animated: !isHeadless)
    }

    private func unpinShelf(id: ShelfID) {
        if let openStore = shelfManager.store(for: id) {
            openStore.setPinned(false)
        }
        historyStore.removePinnedShelf(id: id)
    }

    private func currentPinnedSnapshots() -> [ShelfSnapshot] {
        var result: [ShelfSnapshot] = []
        var seenIDs = Set<ShelfID>()

        for id in shelfManager.orderedShelfIDs {
            guard let store = shelfManager.store(for: id), store.isPinned else { continue }
            let snapshot = ShelfSnapshot(store: store, includeBookmarks: false)
            result.append(snapshot)
            seenIDs.insert(id)
        }
        for persisted in historyStore.pinnedShelves where !seenIDs.contains(persisted.id) {
            result.append(persisted)
        }
        return result
    }

    private func syncPinnedHistory(for store: ShelfStore) {
        guard store.state != .closing else { return }
        if store.isPinned {
            if !store.items.isEmpty {
                historyStore.upsertPinnedShelf(ShelfSnapshot(store: store))
            }
        } else if historyStore.pinnedShelves.contains(where: { $0.id == store.id }) {
            historyStore.removePinnedShelf(id: store.id)
        }
    }

    private func syncPinnedShelvesHistory() {
        for id in shelfManager.orderedShelfIDs {
            guard let store = shelfManager.store(for: id) else { continue }
            syncPinnedHistory(for: store)
        }
    }

    public func syncWatchedFiles() {
        var urls: [URL] = []
        for id in shelfManager.orderedShelfIDs {
            guard let store = shelfManager.store(for: id) else { continue }
            for item in store.items {
                if case .file(let fp) = item.payload {
                    urls.append(fp.url)
                }
            }
        }
        fileMonitor.updateWatchedFileURLs(urls)
    }

    private func handleMonitoredDirectoryChanged(_ directoryPath: String) {
        for id in shelfManager.orderedShelfIDs {
            guard let store = shelfManager.store(for: id) else { continue }
            let containsDir = store.items.contains { item in
                guard case .file(let fp) = item.payload else { return false }
                let parent = FilePayload.canonicalDedupPath(for: fp.url.deletingLastPathComponent())
                return parent == directoryPath
            }
            if containsDir {
                _ = store.revalidateFiles(removeMissing: false)
                shelfManager.presenter(for: id)?.updateForStoreChange()
            }
        }
    }

    private func installSystemObservers() {
        removeSystemObservers()

        screenObserverToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenParametersDidChange()
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        wakeObserverToken = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }

        sessionActiveObserverToken = wsCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
    }

    private func removeSystemObservers() {
        if let token = screenObserverToken {
            NotificationCenter.default.removeObserver(token)
            screenObserverToken = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let token = wakeObserverToken {
            wsCenter.removeObserver(token)
            wakeObserverToken = nil
        }
        if let token = sessionActiveObserverToken {
            wsCenter.removeObserver(token)
            sessionActiveObserverToken = nil
        }
    }

    private func resolvedVisibleFrame(near point: CGPoint) -> CGRect {
        if let matching = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            return ShelfPositioner.safeVisibleFrame(
                for: matching.frame,
                visibleFrame: matching.visibleFrame,
                safeAreaTop: matching.safeAreaInsets.top
            )
        }
        if let main = NSScreen.main {
            return ShelfPositioner.safeVisibleFrame(
                for: main.frame,
                visibleFrame: main.visibleFrame,
                safeAreaTop: main.safeAreaInsets.top
            )
        }
        if let first = NSScreen.screens.first {
            return ShelfPositioner.safeVisibleFrame(
                for: first.frame,
                visibleFrame: first.visibleFrame,
                safeAreaTop: first.safeAreaInsets.top
            )
        }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

@MainActor
private final class CoordinatorPresenterFactoryProxy: ShelfPresenterFactory {
    weak var owner: AppCoordinator?

    func makePresenter(for store: ShelfStore) -> any ShelfPresenter {
        if let owner {
            return owner.makePresenter(for: store)
        }
        return ShelfWindowController(store: store)
    }
}

@MainActor
private final class CoordinatorMainMenuTarget: NSObject {
    weak var coordinator: AppCoordinator?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    @objc func handleOpenSettings() {
        coordinator?.showSettings(tab: .general)
    }

    @objc func handleGuardedQuit() {
        // Only honor ⌘Q from the hidden mainMenu when Settings is key; floating shelves never accidentally quit the daemon.
        if coordinator?.settingsWindowController?.window?.isKeyWindow == true {
            NSApplication.shared.terminate(nil)
        }
    }
}
