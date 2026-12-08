import AppKit
import Carbon
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import QuickShelfCore
@testable import QuickShelfUI

private final class MockCarbonHotkeyBackend: CarbonHotkeyBackend, @unchecked Sendable {
    private let lock = NSLock()

    var installStatus: OSStatus = noErr
    var statusByKeyCode: [UInt32: OSStatus] = [:]
    var failSequoiaOptionOnly = false

    private(set) var installCount = 0
    private(set) var removeHandlerCount = 0
    private(set) var registerCalls: [(keyCode: UInt32, modifiers: UInt32, id: UInt32)] = []
    private(set) var unregisteredTokens: [UInt] = []
    private var nextToken: UInt = 100

    func installHandler() -> CarbonCallOutcome {
        lock.lock()
        defer { lock.unlock() }
        installCount += 1
        guard installStatus == noErr else {
            return .failure(installStatus)
        }
        nextToken += 1
        return .success(nextToken)
    }

    func removeHandler(_ token: UInt) {
        lock.lock()
        defer { lock.unlock() }
        removeHandlerCount += 1
    }

    func registerHotKey(
        keyCode: UInt32,
        modifiers: UInt32,
        signature: OSType,
        id: UInt32
    ) -> CarbonCallOutcome {
        lock.lock()
        defer { lock.unlock() }
        registerCalls.append((keyCode, modifiers, id))

        if failSequoiaOptionOnly {
            let binding = HotkeyBinding(keyCode: keyCode, modifiers: modifiers, isEnabled: true)
            if binding.isSequoiaOptionOnlyRisk {
                return .failure(-9868)
            }
        }
        if let customStatus = statusByKeyCode[keyCode], customStatus != noErr {
            return .failure(customStatus)
        }
        nextToken += 1
        return .success(nextToken)
    }

    func unregisterHotKey(_ token: UInt) {
        lock.lock()
        defer { lock.unlock() }
        unregisteredTokens.append(token)
    }
}

private final class NotchTestPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        "PromisedNotchImage.png"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor
private final class MockShelfDragSource: ShelfDraggingSource {
    let sourceShelfID: ShelfID
    init(sourceShelfID: ShelfID = UUID()) {
        self.sourceShelfID = sourceShelfID
    }
}

@MainActor
private final class NotchTestDraggingInfo: NSObject, @MainActor NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = [.copy, .move, .generic]
    var draggingLocation: NSPoint = NSPoint(x: 40, y: 20)
    var draggedImageLocation: NSPoint = .zero
    var draggedImage: NSImage?
    var draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(
        draggingDestinationWindow: NSWindow? = nil,
        draggingPasteboard: NSPasteboard,
        draggingSource: Any? = nil
    ) {
        self.draggingDestinationWindow = draggingDestinationWindow
        self.draggingPasteboard = draggingPasteboard
        self.draggingSource = draggingSource
        super.init()
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}

    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? {
        nil
    }

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [],
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func resetSpringLoading() {}
}

@Suite("Triggers, Hotkeys & Notch Tests", .serialized)
@MainActor
struct TriggersAndNotchTests {
    private func ensureHeadlessApp() {
        let app = NSApplication.shared
        if app.activationPolicy() != .prohibited {
            app.setActivationPolicy(.prohibited)
        }
    }

    // MARK: - MouseShakeMonitor Hardening (P0-08, P0-09, P1-01, P1-02, P1-03)

    @Test("P0-08: Monotonic timestamps survive -3ms jitter and deduplicate overlapping global+local samples")
    func monotonicTimestampsAndDuplicateDedup() {
        ensureHeadlessApp()
        var samples: [ShakeSample] = []
        let detector = ShakeDetector()
        var triggered = false

        let monitor = MouseShakeMonitor(
            onSample: { sample in
                samples.append(sample)
                if case .triggered = detector.process(sample) {
                    triggered = true
                }
            },
            onShiftDragTrigger: nil
        )
        monitor.seedIdleDragChangeCountForTesting(5)

        // Feed a vigorous shake with an overlapping duplicate (dt=0.5ms, dist=0.5pt)
        // and a -3ms backward clock-skew sample mid-gesture.
        let events: [(CGPoint, TimeInterval)] = [
            (CGPoint(x: 400, y: 400), 10.000),
            (CGPoint(x: 400.4, y: 400.2), 10.0005), // Duplicate global+local echo -> dropped
            (CGPoint(x: 490, y: 401), 10.050),
            (CGPoint(x: 445, y: 400), 10.047),      // -3ms clock skew -> clamped monotonically!
            (CGPoint(x: 395, y: 399), 10.100),
            (CGPoint(x: 492, y: 402), 10.150),
            (CGPoint(x: 392, y: 398), 10.200)
        ]

        for (loc, ts) in events {
            monitor.processSyntheticEventForTesting(
                type: .leftMouseDragged,
                location: loc,
                timestamp: ts,
                dragPasteboardChangeCount: 6,
                hardwareLeftDown: true
            )
        }

        // Duplicate echo was filtered out
        #expect(samples.count == events.count - 1)
        // Strictly monotonically non-decreasing timestamps
        for idx in 1..<samples.count {
            #expect(samples[idx].timestamp >= samples[idx - 1].timestamp)
        }
        // Shake still triggered cleanly despite -3ms jitter
        #expect(triggered == true)
    }

    @Test("P0-09: 1000Hz high-polling mouse drag stream is rate-capped to ~120Hz")
    func highPollingMouseRateCappedTo120Hz() {
        ensureHeadlessApp()
        var samples: [ShakeSample] = []
        let monitor = MouseShakeMonitor(onSample: { samples.append($0) })
        monitor.seedIdleDragChangeCountForTesting(1)

        // 500 samples over 0.500s (1000Hz) moving 2pt per millisecond
        for i in 0..<500 {
            let t = 1.0 + Double(i) * 0.001
            let x = 200.0 + CGFloat(i) * 2.0
            monitor.processSyntheticEventForTesting(
                type: .leftMouseDragged,
                location: CGPoint(x: x, y: 300),
                timestamp: t,
                dragPasteboardChangeCount: 2,
                hardwareLeftDown: true
            )
        }

        // 0.5s at 120Hz is ~60 samples (allow small tolerance, must be far below 500)
        #expect(samples.count >= 45)
        #expect(samples.count <= 75)
    }

    @Test("P1-01: Ignored bundleIdentifier and full-screen app exclusion block shake, modifier, and notch arming")
    func ignoredAppsAndFullScreenExclusion() {
        ensureHeadlessApp()
        var samples: [ShakeSample] = []
        var modifierTriggers: [CGPoint] = []
        var dragTransitions: [Bool] = []

        let monitor = MouseShakeMonitor(
            onSample: { samples.append($0) },
            onShiftDragTrigger: { modifierTriggers.append($0) }
        )
        monitor.ignoredBundleIdentifiers = ["com.figma.Desktop"]
        monitor.ignoreFullScreenApps = true
        monitor.onDragActivityChanged = { dragTransitions.append($0) }
        monitor.seedIdleDragChangeCountForTesting(10)

        // 1. Ignored app (Figma) frontmost -> everything suppressed
        monitor.frontmostAppProvider = { ("com.figma.Desktop", false) }
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 300, y: 300),
            timestamp: 1.0,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            modifierFlags: .shift
        )
        #expect(samples.isEmpty)
        #expect(modifierTriggers.isEmpty)
        #expect(dragTransitions.isEmpty)

        // 2. Full-screen app frontmost with ignoreFullScreenApps == true -> suppressed
        monitor.frontmostAppProvider = { ("com.apple.Safari", true) }
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 350, y: 300),
            timestamp: 1.1,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            modifierFlags: .shift
        )
        #expect(samples.isEmpty)
        #expect(modifierTriggers.isEmpty)
        #expect(dragTransitions.isEmpty)

        // 3. Disabling ignoreFullScreenApps allows full-screen Safari drags
        monitor.ignoreFullScreenApps = false
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 360, y: 300),
            timestamp: 1.2,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            modifierFlags: []
        )
        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 360, y: 300),
            timestamp: 1.25,
            dragPasteboardChangeCount: 11,
            hardwareLeftDown: true,
            modifierFlags: .shift
        )
        #expect(samples.count == 1)
        #expect(modifierTriggers.count == 1)
        #expect(dragTransitions == [true])
    }

    @Test("P1-01: Pre-held Shift does not false-trigger; stationary .flagsChanged and configurable modifiers work")
    func preHeldModifierGuardAndConfigurableModifiers() {
        ensureHeadlessApp()
        var triggers: [CGPoint] = []
        let monitor = MouseShakeMonitor(
            onSample: { _ in },
            onShiftDragTrigger: { triggers.append($0) }
        )

        // Bidirectional sync between modifierTrigger and isShiftTriggerEnabled
        #expect(monitor.modifierTrigger == .shift)
        #expect(monitor.isShiftTriggerEnabled == true)
        monitor.isShiftTriggerEnabled = false
        #expect(monitor.modifierTrigger == .off)
        monitor.isShiftTriggerEnabled = true
        #expect(monitor.modifierTrigger == .shift)
        monitor.modifierTrigger = .option
        #expect(monitor.isShiftTriggerEnabled == true)

        // Pre-held Option BEFORE mouseDown must NOT trigger during drag
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDown,
            location: CGPoint(x: 100, y: 100),
            timestamp: 1.0,
            dragPasteboardChangeCount: 20,
            hardwareLeftDown: true,
            modifierFlags: .option
        )
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 150, y: 100),
            timestamp: 1.05,
            dragPasteboardChangeCount: 21,
            hardwareLeftDown: true,
            modifierFlags: .option
        )
        #expect(triggers.isEmpty)

        // Releasing Option, then pressing Option while stationary (.flagsChanged) fires immediately
        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 150, y: 100),
            timestamp: 1.10,
            dragPasteboardChangeCount: 21,
            hardwareLeftDown: true,
            modifierFlags: []
        )
        // Conflicting modifier combo (Option + Command) must NOT fire Option-only trigger
        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 150, y: 100),
            timestamp: 1.12,
            dragPasteboardChangeCount: 21,
            hardwareLeftDown: true,
            modifierFlags: [.option, .command]
        )
        #expect(triggers.isEmpty)

        // Clean rising-edge Option press via .flagsChanged fires once
        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 150, y: 100),
            timestamp: 1.15,
            dragPasteboardChangeCount: 21,
            hardwareLeftDown: true,
            modifierFlags: .option
        )
        #expect(triggers.count == 1)

        monitor.processSyntheticEventForTesting(
            type: .leftMouseUp,
            location: CGPoint(x: 150, y: 100),
            timestamp: 1.20,
            dragPasteboardChangeCount: 21,
            hardwareLeftDown: false
        )
    }

    @Test("P1-02 & P1-03: Three-Finger Drag hysteresis, locktail suppression, and system wake recovery")
    func threeFingerDragHysteresisAndWakeRecovery() {
        ensureHeadlessApp()
        var samples: [ShakeSample] = []
        var triggers: [CGPoint] = []
        var dragTransitions: [Bool] = []

        let monitor = MouseShakeMonitor(
            onSample: { samples.append($0) },
            onShiftDragTrigger: { triggers.append($0) }
        )
        monitor.onDragActivityChanged = { dragTransitions.append($0) }
        monitor.seedIdleDragChangeCountForTesting(30)

        // 1. First drag event arrives with transient hardwareLeftDown == false (Three-Finger Drag glitch)
        //    -> must NOT drop drag prematurely!
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 200, y: 200),
            timestamp: 2.00,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: false
        )
        #expect(dragTransitions == [true])
        #expect(samples.last?.isDragActive == true)

        // 2. Hardware button reports true again 40ms later -> drag continues cleanly
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 240, y: 210),
            timestamp: 2.04,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: true
        )
        #expect(dragTransitions == [true])

        // 3. Three-Finger Drag post-lift locktail: cursor stationary for 0.40s (> 0.30s window)
        //    and user taps Shift -> must NOT fire a phantom shelf!
        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 240, y: 210),
            timestamp: 2.44,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: true,
            modifierFlags: .shift
        )
        #expect(triggers.isEmpty)

        // 4. Sustained hardwareLeftDown == false across >= 0.18s hysteresis window ends drag cleanly
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 240, y: 210),
            timestamp: 2.50,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: false
        )
        #expect(dragTransitions == [true]) // Not released yet at t=0 of missing window

        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 240, y: 210),
            timestamp: 2.60,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: false
        )
        #expect(dragTransitions == [true]) // 0.10s < 0.18s hysteresis -> still alive

        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 240, y: 210),
            timestamp: 2.70,
            dragPasteboardChangeCount: 31,
            hardwareLeftDown: false
        )
        #expect(dragTransitions == [true, false])
        #expect(samples.last?.isDragActive == false)

        // 5. System wake recovers stuck active drag cleanly
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 300, y: 300),
            timestamp: 3.00,
            dragPasteboardChangeCount: 32,
            hardwareLeftDown: true
        )
        #expect(dragTransitions == [true, false, true])
        monitor.handleSystemWake()
        #expect(dragTransitions == [true, false, true, false])
    }

    // MARK: - GlobalHotkeyManager (P1-11, P0-14)

    @Test("P0-14 & P1-11: GlobalHotkeyManager is headless-safe, handles Sequoia -9868/conflicts, and uses weak-ID registry")
    func globalHotkeyManagerHeadlessErrorsAndWeakRegistry() throws {
        ensureHeadlessApp()

        // 1. Headless default manager registers zero OS Carbon handlers & dispatches all 4 defaults cleanly
        let headlessManager = GlobalHotkeyManager(isHeadless: true)
        var triggeredActions: [HotkeyAction] = []
        headlessManager.onActionTriggered = { triggeredActions.append($0) }

        let headlessResults = headlessManager.apply(bindings: ShelfSettings.defaultHotkeys)
        #expect(headlessManager.isHandlerInstalledForTesting == false)
        #expect(headlessManager.lastErrors.isEmpty)
        for action in HotkeyAction.allCases {
            if case .success = headlessResults[action] {
                let id = try #require(headlessManager.registeredIDForTesting(action: action))
                #expect(GlobalHotkeyManager.dispatchRegisteredHotKeyForTesting(id: id) == true)
            } else {
                Issue.record("Expected headless success for \(action)")
            }
        }
        #expect(Set(triggeredActions) == Set(HotkeyAction.allCases))
        headlessManager.unregisterAll()

        // 2. Mock Carbon backend: Sequoia -9868 & conflict (-9878) error typing
        let mockBackend = MockCarbonHotkeyBackend()
        mockBackend.failSequoiaOptionOnly = true
        mockBackend.statusByKeyCode[9] = OSStatus(eventHotKeyExistsErr) // Conflict on 'V'

        var customBindings = ShelfSettings.defaultHotkeys
        customBindings[.newEmptyShelf] = HotkeyBinding(
            keyCode: 49,
            modifiers: HotkeyBinding.optionKeyMask, // Option-only -> Sequoia -9868
            isEnabled: true
        )

        var managerOpt: GlobalHotkeyManager? = GlobalHotkeyManager(isHeadless: false, backend: mockBackend)
        let backendResults = try #require(managerOpt?.apply(bindings: customBindings))

        if case .failure(let err) = backendResults[.newEmptyShelf] {
            #expect(err == .sequoiaOptionOnlyBlocked(-9868))
            #expect(err.errorDescription?.contains("-9868") == true)
        } else {
            Issue.record("Expected sequoiaOptionOnlyBlocked(-9868) for Option+Space")
        }

        if case .failure(let err) = backendResults[.newClipboardShelf] {
            #expect(err == .conflictOrSystemReserved(OSStatus(eventHotKeyExistsErr)))
        } else {
            Issue.record("Expected conflictOrSystemReserved for conflicting shortcut")
        }

        if case .success = backendResults[.reopenLastShelf] {
            // Expected
        } else {
            Issue.record("Expected safe ⌃⌥R binding to succeed")
        }

        #expect(managerOpt?.lastErrors.count == 2)
        let reopenID = try #require(managerOpt?.registeredIDForTesting(action: .reopenLastShelf))
        #expect(GlobalHotkeyManager.hasLiveRegistryEntryForTesting(id: reopenID) == true)

        // 3. Deallocation safety: releasing manager unregisters Carbon refs & prunes weak registry
        managerOpt = nil
        #expect(GlobalHotkeyManager.dispatchRegisteredHotKeyForTesting(id: reopenID) == false)
        #expect(GlobalHotkeyManager.hasLiveRegistryEntryForTesting(id: reopenID) == false)
        #expect(mockBackend.removeHandlerCount == 1)
        #expect(mockBackend.unregisteredTokens.count == 2) // reopenLastShelf + toggleVisibilityAllShelves

        // 4. Handler install failure surfaces .handlerInstallFailed cleanly
        let failingBackend = MockCarbonHotkeyBackend()
        failingBackend.installStatus = OSStatus(eventInternalErr)
        let failingManager = GlobalHotkeyManager(isHeadless: false, backend: failingBackend)
        let failResults = failingManager.apply(bindings: ShelfSettings.defaultHotkeys)
        for action in HotkeyAction.allCases {
            if case .failure(let err) = failResults[action] {
                #expect(err == .handlerInstallFailed(OSStatus(eventInternalErr)))
            } else {
                Issue.record("Expected handlerInstallFailed for \(action)")
            }
        }
    }

    // MARK: - NotchGeometry & NotchDropController (P1-04, P0-03, P0-14)

    @Test("P1-04: NotchScreenGeometry handles notched MacBook, non-notched fallback, negative dual-monitor, and Full-Screen safe top")
    func notchGeometryCalculations() throws {
        // 1. 14" MacBook Pro with physical notch (1512×982, safeAreaTop=37)
        let mbpFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let mbpFullScreenVisible = mbpFrame // In Full-Screen Space, visibleFrame.maxY == screenFrame.maxY
        let auxLeft = CGRect(x: 0, y: 945, width: 656, height: 37)
        let auxRight = CGRect(x: 856, y: 945, width: 656, height: 37)

        let notched = try #require(NotchScreenGeometry.compute(
            screenFrame: mbpFrame,
            visibleFrame: mbpFullScreenVisible,
            safeAreaTop: 37,
            auxiliaryTopLeftArea: auxLeft,
            auxiliaryTopRightArea: auxRight,
            allowTopEdgeFallback: false
        ))
        #expect(notched.hasPhysicalNotch == true)
        #expect(notched.dropZoneRect == CGRect(x: 656, y: 945, width: 200, height: 37))
        #expect(notched.expandedDropRect == CGRect(x: 628, y: 905, width: 256, height: 77))
        #expect(notched.expandedDropRect.maxY == mbpFrame.maxY)
        #expect(notched.safeVisibleFrame.maxY == 945)

        // 2. Non-notched external display (2560×1440, safeAreaTop=0)
        let extFrame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let extVisible = CGRect(x: 0, y: 40, width: 2560, height: 1375)
        let fallbackOff = NotchScreenGeometry.compute(
            screenFrame: extFrame,
            visibleFrame: extVisible,
            safeAreaTop: 0,
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            allowTopEdgeFallback: false
        )
        #expect(fallbackOff == nil)

        let fallbackOn = try #require(NotchScreenGeometry.compute(
            screenFrame: extFrame,
            visibleFrame: extVisible,
            safeAreaTop: 0,
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil,
            allowTopEdgeFallback: true
        ))
        #expect(fallbackOn.hasPhysicalNotch == false)
        #expect(fallbackOn.dropZoneRect == CGRect(x: 1190, y: 1412, width: 180, height: 28))
        #expect(fallbackOn.expandedDropRect == CGRect(x: 1162, y: 1372, width: 236, height: 68))

        // 3. Secondary notched built-in display positioned at negative X (-1512..0)
        let negFrame = CGRect(x: -1512, y: 0, width: 1512, height: 982)
        let negVisible = CGRect(x: -1512, y: 0, width: 1512, height: 945)
        let negAuxLeft = CGRect(x: -1512, y: 945, width: 656, height: 37)
        let negAuxRight = CGRect(x: -656, y: 945, width: 656, height: 37)

        let negNotched = try #require(NotchScreenGeometry.compute(
            screenFrame: negFrame,
            visibleFrame: negVisible,
            safeAreaTop: 37,
            auxiliaryTopLeftArea: negAuxLeft,
            auxiliaryTopRightArea: negAuxRight,
            allowTopEdgeFallback: true
        ))
        #expect(negNotched.dropZoneRect == CGRect(x: -856, y: 945, width: 200, height: 37))
        #expect(negNotched.expandedDropRect == CGRect(x: -884, y: 905, width: 256, height: 77))
    }

    @Test("P1-04 & P0-14: NotchDropController arms only during active drag, stays invisible in headless mode, expands on hover, and delivers drops")
    func notchControllerDynamicArmingHoverAndDrop() throws {
        ensureHeadlessApp()
        let controller = NotchDropController(isHeadless: true)
        defer { controller.teardown() }

        let notchedMetrics = NotchScreenMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeAreaTop: 37,
            auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 656, height: 37),
            auxiliaryTopRightArea: CGRect(x: 856, y: 945, width: 656, height: 37)
        )
        let externalMetrics = NotchScreenMetrics(
            screenFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1512, y: 0, width: 1920, height: 1055),
            safeAreaTop: 0,
            auxiliaryTopLeftArea: nil,
            auxiliaryTopRightArea: nil
        )

        var currentScreens = [notchedMetrics, externalMetrics]
        controller.screenMetricsProvider = { currentScreens }
        controller.recalculateForCurrentScreens()

        #expect(controller.activeGeometries.count == 2)
        #expect(controller.isArmed == false)

        let panel0 = try #require(controller.zonePanelForTesting(at: 0))
        #expect(panel0.ignoresMouseEvents == true)
        #expect(panel0.isVisible == false)
        #expect(panel0.level.rawValue == NSWindow.Level.statusBar.rawValue + 1)

        // Arm during active drag: ignoresMouseEvents flips false, still NEVER ordered visible in headless mode!
        controller.setDragActive(true)
        #expect(controller.isArmed == true)
        #expect(panel0.ignoresMouseEvents == false)
        #expect(panel0.isVisible == false)
        #expect(panel0.frame == controller.activeGeometries[0].dropZoneRect)

        // Hover supported drag -> expands to expandedDropRect; exit -> collapses back
        let dropView0 = try #require(controller.zoneDropViewForTesting(at: 0))
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.setString("Notch drop payload", forType: .string)
        let dragInfo = NotchTestDraggingInfo(draggingDestinationWindow: panel0, draggingPasteboard: pb)

        #expect(dropView0.draggingEntered(dragInfo) == .copy)
        #expect(controller.isZoneExpandedForTesting(at: 0) == true)
        #expect(panel0.frame == controller.activeGeometries[0].expandedDropRect)

        dropView0.draggingExited(dragInfo)
        #expect(controller.isZoneExpandedForTesting(at: 0) == false)
        #expect(panel0.frame == controller.activeGeometries[0].dropZoneRect)

        // Perform drop -> delivers payloads, notch-below anchor, safeVisibleFrame, and disarms!
        var deliveredPayloads: [ShelfItemPayload] = []
        var deliveredAnchor: CGPoint = .zero
        var deliveredVisible: CGRect = .zero
        controller.onDropPayloads = { payloads, anchor, visible in
            deliveredPayloads = payloads
            deliveredAnchor = anchor
            deliveredVisible = visible
        }

        #expect(dropView0.draggingEntered(dragInfo) == .copy)
        #expect(dropView0.performDragOperation(dragInfo) == true)
        #expect(deliveredPayloads.count == 1)
        #expect(deliveredAnchor.x == controller.activeGeometries[0].dropZoneRect.midX)
        #expect(deliveredAnchor.y < controller.activeGeometries[0].dropZoneRect.minY)
        #expect(deliveredVisible.maxY == 945)
        #expect(controller.isArmed == false)
        #expect(panel0.ignoresMouseEvents == true)

        // Promise drop delivery (P0-03)
        controller.setDragActive(true)
        let promisePB = NSPasteboard.withUniqueName()
        defer { promisePB.releaseGlobally() }
        let promiseDelegate = NotchTestPromiseDelegate()
        let provider = NSFilePromiseProvider(
            fileType: UTType.png.identifier,
            delegate: promiseDelegate
        )
        promisePB.writeObjects([provider])
        let promiseInfo = NotchTestDraggingInfo(draggingDestinationWindow: panel0, draggingPasteboard: promisePB)

        var receivedPromiseCount = 0
        controller.onDropFilePromises = { receivers, _, _ in
            receivedPromiseCount = receivers.count
        }
        #expect(dropView0.draggingEntered(promiseInfo) == .copy)
        #expect(dropView0.performDragOperation(promiseInfo) == true)
        #expect(receivedPromiseCount == 1)
        #expect(controller.isArmed == false)

        // Disabling prevents arming
        controller.isEnabled = false
        controller.setDragActive(true)
        #expect(controller.isArmed == false)

        // Display unplug recovery: remove notched display & disable fallback -> 0 zones
        controller.isEnabled = true
        controller.allowTopEdgeFallback = false
        currentScreens = [externalMetrics]
        controller.refreshScreens()
        #expect(controller.activeGeometries.isEmpty)
        #expect(controller.zoneCountForTesting == 0)

        // Offscreen preview pill layout sanity (Light & Dark, zero layout ambiguity)
        for appearanceName in [NSAppearance.Name.aqua, NSAppearance.Name.darkAqua] {
            let preview = NotchDropController.makePreviewPillView(width: 256, height: 74, isHovered: true)
            preview.appearance = NSAppearance(named: appearanceName)
            preview.layoutSubtreeIfNeeded()
            #expect(preview.hasAmbiguousLayout == false)
        }
    }

    @Test("P0/P0-14: Disabling shake samples keeps modifier trigger & Notch arming active, re-arms after ignored app, and skips live monitors when headless")
    func decoupledShakeFlagReArmAndHeadlessStartGuard() {
        ensureHeadlessApp()
        var samples: [ShakeSample] = []
        var modifierTriggers: [CGPoint] = []
        var dragTransitions: [Bool] = []

        let monitor = MouseShakeMonitor(
            onSample: { samples.append($0) },
            onShiftDragTrigger: { modifierTriggers.append($0) }
        )
        monitor.isEnabled = true
        monitor.isShakeSampleEnabled = false
        monitor.modifierTrigger = .shift
        monitor.ignoredBundleIdentifiers = ["com.figma.Desktop"]
        monitor.onDragActivityChanged = { dragTransitions.append($0) }
        monitor.seedIdleDragChangeCountForTesting(40)

        // Headless start() must NOT install live NSEvent global/local monitors
        monitor.start()
        #expect(monitor.hasInstalledEventMonitorsForTesting == false)
        defer { monitor.stop() }

        // Active drag with shake samples disabled still arms Notch and fires Shift trigger
        monitor.frontmostAppProvider = { ("com.apple.finder", false) }
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 200, y: 200),
            timestamp: 5.00,
            dragPasteboardChangeCount: 41,
            hardwareLeftDown: true,
            modifierFlags: []
        )
        #expect(samples.isEmpty)
        #expect(dragTransitions == [true])

        monitor.processSyntheticEventForTesting(
            type: .flagsChanged,
            location: CGPoint(x: 200, y: 200),
            timestamp: 5.05,
            dragPasteboardChangeCount: 41,
            hardwareLeftDown: true,
            modifierFlags: .shift
        )
        #expect(samples.isEmpty)
        #expect(modifierTriggers.count == 1)

        // Temporarily switch to ignored app -> disarms drag activity, then returning to Finder re-arms!
        monitor.frontmostAppProvider = { ("com.figma.Desktop", false) }
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 240, y: 200),
            timestamp: 5.10,
            dragPasteboardChangeCount: 41,
            hardwareLeftDown: true,
            modifierFlags: []
        )
        #expect(dragTransitions == [true, false])

        monitor.frontmostAppProvider = { ("com.apple.finder", false) }
        monitor.processSyntheticEventForTesting(
            type: .leftMouseDragged,
            location: CGPoint(x: 280, y: 200),
            timestamp: 5.15,
            dragPasteboardChangeCount: 41,
            hardwareLeftDown: true,
            modifierFlags: []
        )
        #expect(dragTransitions == [true, false, true])

        // Mouse up disarms cleanly without emitting shake sample
        monitor.processSyntheticEventForTesting(
            type: .leftMouseUp,
            location: CGPoint(x: 280, y: 200),
            timestamp: 5.20,
            dragPasteboardChangeCount: 41,
            hardwareLeftDown: false
        )
        #expect(samples.isEmpty)
        #expect(dragTransitions == [true, false, true, false])
    }

    @Test("P1 & Visual QA: NotchDropController rejects internal QuickShelf drags and renders open-U rim anchored at top-center")
    func notchRejectsInternalShelfDragsAndUsesOpenURim() throws {
        ensureHeadlessApp()
        let controller = NotchDropController(isHeadless: true)
        defer { controller.teardown() }

        let notchedMetrics = NotchScreenMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 945),
            safeAreaTop: 37,
            auxiliaryTopLeftArea: CGRect(x: 0, y: 945, width: 656, height: 37),
            auxiliaryTopRightArea: CGRect(x: 856, y: 945, width: 656, height: 37)
        )
        controller.screenMetricsProvider = { [notchedMetrics] }
        controller.refreshScreens()
        controller.setDragActive(true)

        let panel = try #require(controller.zonePanelForTesting(at: 0))
        let dropView = try #require(controller.zoneDropViewForTesting(at: 0))

        var droppedPayloads = 0
        var droppedPromises = 0
        controller.onDropPayloads = { payloads, _, _ in droppedPayloads += payloads.count }
        controller.onDropFilePromises = { receivers, _, _ in droppedPromises += receivers.count }

        // 1. Reject drag originating from a ShelfDraggingSource
        let pbSource = NSPasteboard.withUniqueName()
        defer { pbSource.releaseGlobally() }
        pbSource.setString("Internal shelf drag", forType: .string)
        let sourceDrag = NotchTestDraggingInfo(
            draggingDestinationWindow: panel,
            draggingPasteboard: pbSource,
            draggingSource: MockShelfDragSource()
        )
        #expect(dropView.draggingEntered(sourceDrag) == [])
        #expect(dropView.draggingUpdated(sourceDrag) == [])
        #expect(dropView.performDragOperation(sourceDrag) == false)
        #expect(controller.isZoneExpandedForTesting(at: 0) == false)

        // 2. Reject drag carrying QuickShelf internalSourceShelfType on pasteboard (even with draggingSource == nil)
        let pbInternal = NSPasteboard.withUniqueName()
        defer { pbInternal.releaseGlobally() }
        let item = NSPasteboardItem()
        item.setString("Internal image/text", forType: .string)
        item.setString(UUID().uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
        pbInternal.writeObjects([item])
        let pasteboardDrag = NotchTestDraggingInfo(
            draggingDestinationWindow: panel,
            draggingPasteboard: pbInternal,
            draggingSource: nil
        )
        #expect(dropView.draggingEntered(pasteboardDrag) == [])
        #expect(dropView.draggingUpdated(pasteboardDrag) == [])
        #expect(dropView.performDragOperation(pasteboardDrag) == false)
        #expect(droppedPayloads == 0)
        #expect(droppedPromises == 0)

        // 3. Visual QA geometry invariants: top-center anchor (0.5, 1.0) & open-U rim path (top midpoint unstroked)
        let anchor = try #require(controller.zonePillAnchorPointForTesting(at: 0))
        #expect(anchor == CGPoint(x: 0.5, y: 1.0))

        dropView.layoutSubtreeIfNeeded()
        let rimPath = try #require(controller.zoneGlowRimPathForTesting(at: 0))
        let strokedRim = rimPath.copy(strokingWithWidth: 2.0, lineCap: .butt, lineJoin: .round, miterLimit: 4.0)
        let bounds = dropView.bounds
        // Top-center edge MUST NOT be stroked (open U-shape flush with hardware bezel)
        #expect(!strokedRim.contains(CGPoint(x: bounds.midX, y: bounds.maxY - 0.5)))
        // Bottom-center edge MUST be stroked
        #expect(strokedRim.contains(CGPoint(x: bounds.midX, y: bounds.minY + 1.0)))
    }
}
