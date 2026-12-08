import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class ShelfWindowController: NSObject, ShelfPresenter, NSWindowDelegate {
    public let store: ShelfStore
    public let panel: ShelfPanel
    public let dropView: ShelfDropView

    public var shelfID: ShelfID { store.id }
    public var currentFrame: CGRect { panel.frame }
    public private(set) var isPresented: Bool = false

    private var isHeadless: Bool {
        store.configuration.isHeadlessTesting
            || NSApplication.shared.activationPolicy() == .prohibited
            || ProcessInfo.processInfo.environment["QUICKSHELF_HEADLESS_TEST"] == "1"
    }

    nonisolated(unsafe) private var graceTimer: Timer?
    nonisolated(unsafe) private var localKeyMonitorToken: Any?

    private var isClosing = false
    private var gracePressedExtensionCount = 0
    private let maxLiveGracePressedExtensions = 25 // Up to ~10s while user is still holding a file to drop

    public init(store: ShelfStore) {
        self.store = store
        let initialSize = store.configuration.defaultPanelSize
        let contentRect = NSRect(origin: .zero, size: initialSize)
        self.panel = ShelfPanel(contentRect: contentRect)
        self.dropView = ShelfDropView(store: store, frame: NSRect(origin: .zero, size: initialSize))
        super.init()

        dropView.autoresizingMask = [.width, .height]
        panel.contentView = dropView
        panel.delegate = self

        panel.onEscapePressed = { [weak self] in
            self?.store.requestClose()
        }

        panel.onPasteRequested = { [weak self] in
            self?.dropView.pasteFromGeneralPasteboard()
        }

        dropView.onDragEntered = { [weak self] in
            self?.stopGraceTimer()
        }

        dropView.onDragExited = { [weak self] in
            self?.rescheduleGraceTimerIfAwaitingShake()
        }

        dropView.onItemsChanged = { [weak self] in
            self?.handleDropViewUpdate()
        }
    }

    deinit {
        graceTimer?.invalidate()
        graceTimer = nil
        if let token = localKeyMonitorToken {
            NSEvent.removeMonitor(token)
            localKeyMonitorToken = nil
        }
    }

    public func showNear(origin: CGPoint) {
        guard !isClosing else { return }

        panel.setFrameOrigin(origin)
        isPresented = true

        if isHeadless {
            panel.ignoresMouseEvents = true
            panel.alphaValue = 0
        } else {
            panel.ignoresMouseEvents = false
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            installKeyMonitorIfNeeded()
        }

        if case .awaitingInitialDrop(reason: .shake) = store.state, store.items.isEmpty {
            gracePressedExtensionCount = 0
            scheduleGraceTimer(duration: store.configuration.emptyShakeGraceDuration)
        }
    }

    public func closeImmediately() {
        guard !isClosing else { return }
        isClosing = true
        isPresented = false

        stopGraceTimer()
        removeKeyMonitor()

        dropView.prepareForClose()

        panel.onEscapePressed = nil
        panel.onPasteRequested = nil
        panel.delegate = nil
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    public func flashValidationError(_ message: String) {
        dropView.showValidationError(message)
    }

    public func handleDropViewUpdate() {
        dropView.refreshItems()
        if !store.items.isEmpty {
            stopGraceTimer()
        }
    }

    // MARK: - NSWindowDelegate

    public func windowWillClose(_ notification: Notification) {
        guard !isClosing else { return }
        store.requestClose()
    }

    // MARK: - Grace Timer & Key Monitor

    private func scheduleGraceTimer(duration: TimeInterval) {
        stopGraceTimer()
        guard duration > 0 else {
            handleGraceTimerFired()
            return
        }

        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleGraceTimerFired()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        graceTimer = timer
    }

    private func rescheduleGraceTimerIfAwaitingShake() {
        guard !isClosing,
              case .awaitingInitialDrop(reason: .shake) = store.state,
              store.items.isEmpty,
              !dropView.isDropTargeted else {
            return
        }
        gracePressedExtensionCount = 0
        scheduleGraceTimer(duration: store.configuration.emptyShakeGraceDuration)
    }

    private func handleGraceTimerFired() {
        graceTimer = nil
        guard !isClosing,
              case .awaitingInitialDrop(reason: .shake) = store.state,
              store.items.isEmpty,
              !dropView.isDropTargeted else {
            return
        }

        if !isHeadless && (NSEvent.pressedMouseButtons & 1) != 0 && gracePressedExtensionCount < maxLiveGracePressedExtensions {
            gracePressedExtensionCount += 1
            scheduleGraceTimer(duration: 0.4)
            return
        }

        store.handleEmptyGraceTimeout()
    }

    private func stopGraceTimer() {
        graceTimer?.invalidate()
        graceTimer = nil
    }

    private func installKeyMonitorIfNeeded() {
        guard localKeyMonitorToken == nil else { return }
        localKeyMonitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.isClosing else { return event }
            if event.keyCode == 53 && (self.panel.isKeyWindow || self.panel.frame.contains(NSEvent.mouseLocation)) {
                self.store.requestClose()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let token = localKeyMonitorToken {
            NSEvent.removeMonitor(token)
            localKeyMonitorToken = nil
        }
    }
}
