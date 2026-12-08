import AppKit
import Carbon
import Foundation
import QuickShelfCore

public enum HotkeyRegistrationError: LocalizedError, Sendable, Equatable {
    case sequoiaOptionOnlyBlocked(OSStatus) // -9868
    case conflictOrSystemReserved(OSStatus)
    case handlerInstallFailed(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .sequoiaOptionOnlyBlocked(let status):
            return "macOS blocked this Option-only shortcut (error \(status)). Include Control (⌃) or Command (⌘) for macOS 15 Sequoia compatibility."
        case .conflictOrSystemReserved(let status):
            return "Shortcut is already in use or reserved by the system (error \(status))."
        case .handlerInstallFailed(let status):
            return "Failed to install the global hotkey event handler (error \(status))."
        }
    }
}

internal enum CarbonCallOutcome: Sendable {
    case success(UInt)
    case failure(OSStatus)
}

/// Abstracts Carbon hotkey calls so unit tests can simulate Sequoia `-9868`, conflicts, and
/// handler failures without ever touching OS-level Carbon registrations.
internal protocol CarbonHotkeyBackend: Sendable {
    func installHandler() -> CarbonCallOutcome
    func removeHandler(_ token: UInt)
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, signature: OSType, id: UInt32) -> CarbonCallOutcome
    func unregisterHotKey(_ token: UInt)
}

private let quickShelfHotKeySignature: OSType = 0x5153484B // 'QSHK'
private let sequoiaOptionOnlyBlockedStatus: OSStatus = -9868

@MainActor
private final class WeakHotkeyTarget {
    weak var manager: GlobalHotkeyManager?
    let action: HotkeyAction

    init(manager: GlobalHotkeyManager, action: HotkeyAction) {
        self.manager = manager
        self.action = action
    }
}

/// Static `@MainActor` weak-ID registry routing Carbon hotkey callbacks safely without ever
/// passing raw `Unmanaged.passUnretained(self)` pointers into C callbacks (P1-11).
@MainActor
private enum HotkeyRegistry {
    private static var nextID: UInt32 = 1
    private static var entries: [UInt32: WeakHotkeyTarget] = [:]

    static func register(manager: GlobalHotkeyManager, action: HotkeyAction) -> UInt32 {
        var candidate = nextID
        while candidate == 0 || entries[candidate] != nil {
            candidate &+= 1
            if candidate == 0 { candidate = 1 }
        }
        nextID = candidate &+ 1
        if nextID == 0 { nextID = 1 }
        entries[candidate] = WeakHotkeyTarget(manager: manager, action: action)
        return candidate
    }

    static func unregister(ids: [UInt32]) {
        for id in ids {
            entries.removeValue(forKey: id)
        }
    }

    @discardableResult
    static func dispatch(id: UInt32) -> Bool {
        guard let entry = entries[id] else {
            return false
        }
        guard let manager = entry.manager else {
            entries.removeValue(forKey: id)
            return false
        }
        manager.handleTriggeredAction(entry.action)
        return true
    }

    static func hasLiveEntry(for id: UInt32) -> Bool {
        guard let entry = entries[id] else { return false }
        if entry.manager == nil {
            entries.removeValue(forKey: id)
            return false
        }
        return true
    }
}

private func quickShelfCarbonHotKeyEventHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ eventRef: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let eventRef else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )

    guard status == noErr, hotKeyID.signature == quickShelfHotKeySignature else {
        return OSStatus(eventNotHandledErr)
    }

    let dispatchedID = hotKeyID.id
    if Thread.isMainThread {
        let handled = MainActor.assumeIsolated {
            HotkeyRegistry.dispatch(id: dispatchedID)
        }
        return handled ? noErr : OSStatus(eventNotHandledErr)
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                _ = HotkeyRegistry.dispatch(id: dispatchedID)
            }
        }
        return noErr
    }
}

private struct LiveCarbonHotkeyBackend: CarbonHotkeyBackend {
    func installHandler() -> CarbonCallOutcome {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            quickShelfCarbonHotKeyEventHandler,
            1,
            &eventType,
            nil, // NEVER pass Unmanaged.passUnretained(self) — P1-11!
            &handlerRef
        )
        guard status == noErr, let handlerRef else {
            return .failure(status == noErr ? OSStatus(eventInternalErr) : status)
        }
        return .success(UInt(bitPattern: handlerRef))
    }

    func removeHandler(_ token: UInt) {
        guard let ptr = EventHandlerRef(bitPattern: token) else { return }
        _ = RemoveEventHandler(ptr)
    }

    func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        signature: OSType,
        id: UInt32
    ) -> CarbonCallOutcome {
        let hotKeyID = EventHotKeyID(signature: signature, id: id)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        guard status == noErr, let hotKeyRef else {
            return .failure(status == noErr ? OSStatus(eventInternalErr) : status)
        }
        return .success(UInt(bitPattern: hotKeyRef))
    }

    func unregisterHotKey(_ token: UInt) {
        guard let ptr = EventHotKeyRef(bitPattern: token) else { return }
        _ = UnregisterEventHotKey(ptr)
    }
}

@MainActor
public final class GlobalHotkeyManager {
    public var onActionTriggered: (@MainActor (HotkeyAction) -> Void)?
    public private(set) var lastErrors: [HotkeyAction: HotkeyRegistrationError] = [:]

    private let explicitHeadless: Bool
    private let customBackend: (any CarbonHotkeyBackend)?
    private let liveBackend: any CarbonHotkeyBackend

    // Tracked with nonisolated(unsafe) exclusively for deterministic cleanup in deinit.
    nonisolated(unsafe) private var activeHandlerToken: UInt?
    nonisolated(unsafe) private var activeHotKeyTokens: [UInt] = []
    nonisolated(unsafe) private var registeredIDsByAction: [HotkeyAction: UInt32] = [:]
    nonisolated(unsafe) private var activeBackendForCleanup: (any CarbonHotkeyBackend)?

    private var isEffectivelyHeadless: Bool {
        explicitHeadless
            || HeadlessRuntime.isHeadless()
            || NSApplication.shared.activationPolicy() == .prohibited
    }

    public init(isHeadless: Bool = false) {
        self.explicitHeadless = isHeadless
        self.customBackend = nil
        self.liveBackend = LiveCarbonHotkeyBackend()
    }

    internal init(isHeadless: Bool = false, backend: any CarbonHotkeyBackend) {
        self.explicitHeadless = isHeadless
        self.customBackend = backend
        self.liveBackend = backend
    }

    deinit {
        let hotKeyTokens = activeHotKeyTokens
        activeHotKeyTokens.removeAll()
        let handlerToken = activeHandlerToken
        activeHandlerToken = nil
        let registryIDs = Array(registeredIDsByAction.values)
        registeredIDsByAction.removeAll()
        let cleanupBackend = activeBackendForCleanup
        activeBackendForCleanup = nil

        if let cleanupBackend {
            for token in hotKeyTokens {
                cleanupBackend.unregisterHotKey(token)
            }
            if let handlerToken {
                cleanupBackend.removeHandler(handlerToken)
            }
        }

        if !registryIDs.isEmpty {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    HotkeyRegistry.unregister(ids: registryIDs)
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        HotkeyRegistry.unregister(ids: registryIDs)
                    }
                }
            }
        }
    }

    @discardableResult
    public func apply(
        bindings: [HotkeyAction: HotkeyBinding]
    ) -> [HotkeyAction: Result<Void, HotkeyRegistrationError>] {
        unregisterAll()

        var results: [HotkeyAction: Result<Void, HotkeyRegistrationError>] = [:]
        let enabledEntries = bindings.filter { $0.value.isEnabled }
        for (action, binding) in bindings where !binding.isEnabled {
            results[action] = .success(())
        }

        guard !enabledEntries.isEmpty else {
            return results
        }

        // P0-14 / P1-11: Never invoke OS Carbon APIs under headless tests unless an explicit
        // mock test backend was injected via internal initializer.
        let useBackend: (any CarbonHotkeyBackend)?
        if let customBackend {
            useBackend = customBackend
        } else if isEffectivelyHeadless {
            useBackend = nil
        } else {
            useBackend = liveBackend
        }

        if let backend = useBackend {
            activeBackendForCleanup = backend
            switch backend.installHandler() {
            case .success(let handlerToken):
                activeHandlerToken = handlerToken
            case .failure(let status):
                let error = HotkeyRegistrationError.handlerInstallFailed(status)
                for (action, _) in enabledEntries {
                    lastErrors[action] = error
                    results[action] = .failure(error)
                }
                activeBackendForCleanup = nil
                return results
            }
        }

        for action in HotkeyAction.allCases {
            guard let binding = enabledEntries[action] else { continue }
            let registryID = HotkeyRegistry.register(manager: self, action: action)

            if let backend = useBackend {
                switch backend.registerHotKey(
                    keyCode: binding.keyCode,
                    modifiers: binding.modifiers,
                    signature: quickShelfHotKeySignature,
                    id: registryID
                ) {
                case .success(let hotKeyToken):
                    activeHotKeyTokens.append(hotKeyToken)
                    registeredIDsByAction[action] = registryID
                    results[action] = .success(())
                case .failure(let status):
                    HotkeyRegistry.unregister(ids: [registryID])
                    let error = Self.mapRegistrationError(status: status)
                    lastErrors[action] = error
                    results[action] = .failure(error)
                }
            } else {
                // Headless logical registration only: zero Carbon calls, full registry dispatch testability.
                registeredIDsByAction[action] = registryID
                results[action] = .success(())
            }
        }

        // If every registration failed with a backend, clean up the unused handler immediately.
        if let backend = useBackend, registeredIDsByAction.isEmpty, let handlerToken = activeHandlerToken {
            backend.removeHandler(handlerToken)
            activeHandlerToken = nil
            activeBackendForCleanup = nil
        }

        return results
    }

    public func unregisterAll() {
        let hotKeyTokens = activeHotKeyTokens
        activeHotKeyTokens.removeAll()

        let handlerToken = activeHandlerToken
        activeHandlerToken = nil

        let registryIDs = Array(registeredIDsByAction.values)
        registeredIDsByAction.removeAll()

        let cleanupBackend = activeBackendForCleanup
        activeBackendForCleanup = nil

        if let cleanupBackend {
            for token in hotKeyTokens {
                cleanupBackend.unregisterHotKey(token)
            }
            if let handlerToken {
                cleanupBackend.removeHandler(handlerToken)
            }
        }

        if !registryIDs.isEmpty {
            HotkeyRegistry.unregister(ids: registryIDs)
        }

        lastErrors.removeAll()
    }

    public static func mapRegistrationError(status: OSStatus) -> HotkeyRegistrationError {
        if status == sequoiaOptionOnlyBlockedStatus {
            return .sequoiaOptionOnlyBlocked(status)
        }
        return .conflictOrSystemReserved(status)
    }

    internal func handleTriggeredAction(_ action: HotkeyAction) {
        onActionTriggered?(action)
    }

    internal func registeredIDForTesting(action: HotkeyAction) -> UInt32? {
        registeredIDsByAction[action]
    }

    internal var isHandlerInstalledForTesting: Bool {
        activeHandlerToken != nil
    }

    @discardableResult
    internal static func dispatchRegisteredHotKeyForTesting(id: UInt32) -> Bool {
        HotkeyRegistry.dispatch(id: id)
    }

    internal static func hasLiveRegistryEntryForTesting(id: UInt32) -> Bool {
        HotkeyRegistry.hasLiveEntry(for: id)
    }
}
