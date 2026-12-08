import AppKit
import ServiceManagement

@MainActor
public final class MenuBarController: NSObject {
    private let onNewShelf: @MainActor () -> Void
    private let onNewClipboardShelf: @MainActor () -> Void
    private let onCloseAll: @MainActor () -> Void
    private let onToggleShake: @MainActor (Bool) -> Void
    private let onToggleShiftTrigger: @MainActor (Bool) -> Void
    private let onQuit: @MainActor () -> Void

    private let statusItem: NSStatusItem
    private let newShelfItem: NSMenuItem
    private let newClipboardShelfItem: NSMenuItem
    private let closeAllItem: NSMenuItem
    private let shakeToggleItem: NSMenuItem
    private let shiftTriggerToggleItem: NSMenuItem
    private let launchAtLoginItem: NSMenuItem
    private let quitItem: NSMenuItem

    private var isShakeEnabled = true
    private var isShiftTriggerEnabled = true

    public init(
        onNewShelf: @escaping @MainActor () -> Void,
        onNewClipboardShelf: @escaping @MainActor () -> Void = {},
        onCloseAll: @escaping @MainActor () -> Void,
        onToggleShake: @escaping @MainActor (Bool) -> Void,
        onToggleShiftTrigger: @escaping @MainActor (Bool) -> Void = { _ in },
        onQuit: @escaping @MainActor () -> Void
    ) {
        self.onNewShelf = onNewShelf
        self.onNewClipboardShelf = onNewClipboardShelf
        self.onCloseAll = onCloseAll
        self.onToggleShake = onToggleShake
        self.onToggleShiftTrigger = onToggleShiftTrigger
        self.onQuit = onQuit

        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.newShelfItem = NSMenuItem(title: "New Shelf", action: nil, keyEquivalent: "n")
        self.newClipboardShelfItem = NSMenuItem(title: "New Shelf from Clipboard", action: nil, keyEquivalent: "v")
        self.closeAllItem = NSMenuItem(title: "Close All Shelves", action: nil, keyEquivalent: "")
        self.shakeToggleItem = NSMenuItem(title: "Shake to Open Shelf", action: nil, keyEquivalent: "")
        self.shiftTriggerToggleItem = NSMenuItem(title: "Hold Shift While Dragging", action: nil, keyEquivalent: "")
        self.launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")
        self.quitItem = NSMenuItem(title: "Quit QuickShelf", action: nil, keyEquivalent: "q")

        super.init()

        if let button = statusItem.button {
            if let symbol = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: "QuickShelf") {
                symbol.isTemplate = true
                button.image = symbol
            } else {
                button.title = "QS"
            }
            button.toolTip = "QuickShelf — Shake or hold Shift while dragging"
        }

        newShelfItem.target = self
        newShelfItem.action = #selector(handleNewShelf)

        newClipboardShelfItem.target = self
        newClipboardShelfItem.action = #selector(handleNewClipboardShelf)

        closeAllItem.target = self
        closeAllItem.action = #selector(handleCloseAll)
        closeAllItem.isEnabled = false

        shakeToggleItem.target = self
        shakeToggleItem.action = #selector(handleToggleShake)
        shakeToggleItem.state = .on

        shiftTriggerToggleItem.target = self
        shiftTriggerToggleItem.action = #selector(handleToggleShiftTrigger)
        shiftTriggerToggleItem.state = .on

        launchAtLoginItem.target = self
        launchAtLoginItem.action = #selector(handleToggleLaunchAtLogin)
        refreshLaunchAtLoginState()

        quitItem.target = self
        quitItem.action = #selector(handleQuit)

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(newShelfItem)
        menu.addItem(newClipboardShelfItem)
        menu.addItem(closeAllItem)
        menu.addItem(.separator())
        menu.addItem(shakeToggleItem)
        menu.addItem(shiftTriggerToggleItem)
        menu.addItem(launchAtLoginItem)
        menu.addItem(.separator())
        menu.addItem(quitItem)
        statusItem.menu = menu
    }

    public func setShakeEnabled(_ enabled: Bool) {
        isShakeEnabled = enabled
        shakeToggleItem.state = enabled ? .on : .off
    }

    public func setShiftTriggerEnabled(_ enabled: Bool) {
        isShiftTriggerEnabled = enabled
        shiftTriggerToggleItem.state = enabled ? .on : .off
    }

    public func updateActiveShelfCount(_ count: Int) {
        closeAllItem.isEnabled = count > 0
        if let button = statusItem.button {
            button.title = count > 0 ? " \(count)" : ""
        }
    }

    public func teardown() {
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func refreshLaunchAtLoginState() {
        if #available(macOS 13.0, *) {
            launchAtLoginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        } else {
            launchAtLoginItem.isEnabled = false
            launchAtLoginItem.state = .off
        }
    }

    @objc private func handleNewShelf() {
        onNewShelf()
    }

    @objc private func handleNewClipboardShelf() {
        onNewClipboardShelf()
    }

    @objc private func handleCloseAll() {
        onCloseAll()
    }

    @objc private func handleToggleShake() {
        let next = !isShakeEnabled
        setShakeEnabled(next)
        onToggleShake(next)
    }

    @objc private func handleToggleShiftTrigger() {
        let next = !isShiftTriggerEnabled
        setShiftTriggerEnabled(next)
        onToggleShiftTrigger(next)
    }

    @objc private func handleToggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            // If approval in Login Items is needed, open System Settings directly.
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshLaunchAtLoginState()
    }

    @objc private func handleQuit() {
        onQuit()
    }
}
