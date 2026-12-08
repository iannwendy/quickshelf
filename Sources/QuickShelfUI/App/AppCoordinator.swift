import AppKit
import QuickShelfCore

@MainActor
public final class AppCoordinator: ShelfPresenterFactory {
    public let configuration: ShelfConfiguration
    public let shakeDetector: ShakeDetector
    public let shelfManager: ShelfManager
    public private(set) var monitor: MouseShakeMonitor?
    public private(set) var menuBar: MenuBarController?

    public init(
        shakeConfiguration: ShakeConfiguration = ShakeConfiguration(),
        shelfConfiguration: ShelfConfiguration = ShelfConfiguration()
    ) {
        let factoryProxy = CoordinatorPresenterFactoryProxy()
        self.configuration = shelfConfiguration
        self.shakeDetector = ShakeDetector(configuration: shakeConfiguration)
        self.shelfManager = ShelfManager(configuration: shelfConfiguration, presenterFactory: factoryProxy)
        factoryProxy.owner = self
    }

    public func start(installMenuBar: Bool = true, startShakeMonitor: Bool = true) {
        shelfManager.onShelvesCountChanged = { [weak self] count in
            self?.menuBar?.updateActiveShelfCount(count)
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
                    self?.monitor?.isEnabled = enabled
                    if !enabled {
                        self?.shakeDetector.reset()
                    }
                },
                onToggleShiftTrigger: { [weak self] enabled in
                    self?.monitor?.isShiftTriggerEnabled = enabled
                },
                onQuit: {
                    NSApp.terminate(nil)
                }
            )
            controller.setShakeEnabled(monitor?.isEnabled ?? true)
            controller.setShiftTriggerEnabled(monitor?.isShiftTriggerEnabled ?? true)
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
                self.monitor = shakeMonitor
            }
            monitor?.start()
        }
    }

    public func stop() {
        monitor?.stop()
        monitor = nil
        shelfManager.closeAllShelves()
        menuBar?.teardown()
        menuBar = nil
    }

    public func makePresenter(for store: ShelfStore) -> any ShelfPresenter {
        ShelfWindowController(store: store)
    }

    public func handleShakeSample(_ sample: ShakeSample, visibleFrame: CGRect? = nil) {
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
        let cursor = NSEvent.mouseLocation
        let targetFrame = resolvedVisibleFrame(near: cursor)
        shelfManager.openShelf(reason: .manual, cursorLocation: cursor, visibleFrame: targetFrame)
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
        let store = shelfManager.openShelf(reason: .manual, cursorLocation: cursor, visibleFrame: targetFrame)
        _ = store.append(payloads: payloads)
        if let controller = shelfManager.presenter(for: store.id) as? ShelfWindowController {
            controller.handleDropViewUpdate()
        }
        return store
    }

    private func resolvedVisibleFrame(near point: CGPoint) -> CGRect {
        if let matching = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            return matching.visibleFrame
        }
        if let mainFrame = NSScreen.main?.visibleFrame {
            return mainFrame
        }
        if let firstFrame = NSScreen.screens.first?.visibleFrame {
            return firstFrame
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
