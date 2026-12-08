import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class MouseShakeMonitor {
    public var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                resetTrackingState()
            } else if !oldValue {
                // P1-01: Refresh idle drag baseline on re-enable so drags occurring while disabled
                // cannot cause a false system-drag match on the next normal click/drag.
                refreshIdleDragChangeCount()
            }
        }
    }

    /// Independently controls whether shake-gesture `onSample` events are emitted while keeping
    /// modifier-drag triggers and `onDragActivityChanged` (Notch arming) active when `isEnabled == true`.
    public var isShakeSampleEnabled: Bool = true

    /// Configurable modifier key that summons a shelf when pressed during an active drag.
    /// Syncs bidirectionally with `isShiftTriggerEnabled` for backward compatibility.
    public var modifierTrigger: ModifierTrigger = .shift {
        didSet {
            if modifierTrigger == .off || modifierTrigger != oldValue {
                didFireModifierForCurrentPress = false
            }
        }
    }

    public var isShiftTriggerEnabled: Bool {
        get { modifierTrigger != .off }
        set {
            if newValue {
                if modifierTrigger == .off {
                    modifierTrigger = .shift
                }
            } else {
                modifierTrigger = .off
            }
        }
    }

    /// Bundle identifiers of frontmost applications where shake and modifier triggers are suppressed.
    public var ignoredBundleIdentifiers: Set<String> = []

    /// When true, suppresses triggers while the frontmost application is running in full-screen mode.
    public var ignoreFullScreenApps: Bool = true

    /// Injectable frontmost-app probe (defaults to `NSWorkspace` in live runs, neutral in headless tests).
    public var frontmostAppProvider: () -> (bundleIdentifier: String?, isFullScreen: Bool) = {
        MouseShakeMonitor.defaultFrontmostAppInfo()
    }

    /// Fires strictly on drag-activity transitions (`false -> true` when an active system drag is
    /// observed, `true -> false` on release/stop/wake/disable) so `NotchDropController` arms ONLY
    /// during active drags.
    public var onDragActivityChanged: (@MainActor (Bool) -> Void)?

    /// Hysteresis window before concluding an active system drag was released when `hardwareLeftDown`
    /// transiently reads `false` (protects macOS Trackpad Three-Finger Drag against mid-drag resets).
    public var releaseHysteresisDuration: TimeInterval = 0.18

    /// Maximum idle gap since the last drag movement/activation during which a stationary modifier
    /// press still triggers (blocks phantom shelves during macOS Three-Finger Drag's ~0.5s locktail).
    public var dragLockModifierWindow: TimeInterval = 0.30

    private let onSample: @MainActor (ShakeSample) -> Void
    private let onShiftDragTrigger: (@MainActor (CGPoint) -> Void)?

    nonisolated(unsafe) private var globalMonitorToken: Any?
    nonisolated(unsafe) private var localMonitorToken: Any?
    nonisolated(unsafe) private var fallbackTimer: Timer?

    private var isRunning = false
    private var isLeftMouseDown = false
    private var lastIdleDragChangeCount: Int = 0
    private var baselineDragPasteboardChangeCount: Int = 0
    private var isSystemDragObserved = false
    private var lastReportedDragActive = false

    // Monotonic clock & rate-limiting state (P0-08, P0-09)
    private var lastEventTimestamp: TimeInterval = 0
    private var lastMonotonicTimestamp: TimeInterval?
    private var lastEmittedSampleTimestamp: TimeInterval?
    private var lastEmittedSampleLocation: CGPoint?
    private var lastRawDragTimestamp: TimeInterval?
    private var lastRawDragLocation: CGPoint?

    // Modifier trigger state (P1-01)
    private var modifierHeldAtMouseDown = false
    private var didFireModifierForCurrentPress = false
    private var lastModifierTriggerTimestamp: TimeInterval?
    private let modifierTriggerCooldown: TimeInterval = 0.85

    // Three-Finger Drag hysteresis & locktail tracking (P1-02)
    private var missingHardwareDownStartTimestamp: TimeInterval?
    private var missingHardwareDownCount: Int = 0
    private var lastActiveDragMotionTimestamp: TimeInterval = 0
    private var lastTrackedCursorLocation: CGPoint?

    // 120Hz sampling & duplicate-event constants
    private static let minSampleInterval: TimeInterval = 1.0 / 120.0
    private static let duplicateEventTimeWindow: TimeInterval = 0.002
    private static let duplicateEventDistanceThreshold: CGFloat = 1.0
    private static let rateCapBypassDistance: CGFloat = 20.0
    private static let clockResetBackJumpThreshold: TimeInterval = 0.25

    public init(
        onSample: @escaping @MainActor (ShakeSample) -> Void,
        onShiftDragTrigger: (@MainActor (CGPoint) -> Void)? = nil
    ) {
        self.onSample = onSample
        self.onShiftDragTrigger = onShiftDragTrigger
    }

    deinit {
        if let token = globalMonitorToken {
            NSEvent.removeMonitor(token)
            globalMonitorToken = nil
        }
        if let token = localMonitorToken {
            NSEvent.removeMonitor(token)
            localMonitorToken = nil
        }
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        refreshIdleDragChangeCount()

        // P0-14: Never install live global/local NSEvent monitors under automated headless tests.
        if HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited {
            return
        }

        // Zero TCC / Accessibility needed:
        // - Global monitor observes passive mouse events only (no global keyboard/.flagsChanged).
        // - Local monitor additionally observes `.flagsChanged`.
        // - The 120Hz fallback timer polls `NSEvent.modifierFlags` during active presses so
        //   stationary modifier presses in any external app fire within ~8ms with zero TCC!
        let globalMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        let localMask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .flagsChanged]

        globalMonitorToken = NSEvent.addGlobalMonitorForEvents(matching: globalMask) { [weak self] event in
            let eventType = event.type
            // P0-08: Single monotonic clock (`systemUptime`), never mixing IOKit HID `event.timestamp`.
            let timestamp = ProcessInfo.processInfo.systemUptime
            let location = NSEvent.mouseLocation
            let flags = event.modifierFlags.union(NSEvent.modifierFlags)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleMonitorEvent(
                        type: eventType,
                        location: location,
                        timestamp: timestamp,
                        modifierFlags: flags
                    )
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleMonitorEvent(
                            type: eventType,
                            location: location,
                            timestamp: timestamp,
                            modifierFlags: flags
                        )
                    }
                }
            }
        }

        localMonitorToken = NSEvent.addLocalMonitorForEvents(matching: localMask) { [weak self] event in
            let eventType = event.type
            let timestamp = ProcessInfo.processInfo.systemUptime
            let location = NSEvent.mouseLocation
            let flags = event.modifierFlags.union(NSEvent.modifierFlags)
            self?.handleMonitorEvent(
                type: eventType,
                location: location,
                timestamp: timestamp,
                modifierFlags: flags
            )
            return event
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false

        if let token = globalMonitorToken {
            NSEvent.removeMonitor(token)
            globalMonitorToken = nil
        }
        if let token = localMonitorToken {
            NSEvent.removeMonitor(token)
            localMonitorToken = nil
        }
        resetTrackingState()
        lastMonotonicTimestamp = nil
        lastEmittedSampleTimestamp = nil
        lastEmittedSampleLocation = nil
        lastRawDragTimestamp = nil
        lastRawDragLocation = nil
    }

    /// Resets potentially stuck press/drag state and refreshes the drag pasteboard baseline
    /// after system sleep/wake or display/session transitions (P1-03).
    public func handleSystemWake() {
        resetTrackingState()
        refreshIdleDragChangeCount()
        lastMonotonicTimestamp = nil
        lastEmittedSampleTimestamp = nil
        lastEmittedSampleLocation = nil
        lastRawDragTimestamp = nil
        lastRawDragLocation = nil
        lastModifierTriggerTimestamp = nil
    }

    internal var hasInstalledEventMonitorsForTesting: Bool {
        globalMonitorToken != nil || localMonitorToken != nil
    }

    internal func processSyntheticEventForTesting(
        type: NSEvent.EventType,
        location: CGPoint,
        timestamp: TimeInterval,
        dragPasteboardChangeCount: Int,
        hardwareLeftDown: Bool = true,
        shiftDown: Bool = false,
        modifierFlags: NSEvent.ModifierFlags? = nil
    ) {
        let resolvedFlags: NSEvent.ModifierFlags = modifierFlags ?? (shiftDown ? .shift : [])
        processEvent(
            type: type,
            location: location,
            rawTimestamp: timestamp,
            currentDragCount: dragPasteboardChangeCount,
            dragPasteboardHasTypes: true,
            hardwareLeftDown: hardwareLeftDown,
            modifierFlags: resolvedFlags,
            startTimer: false
        )
    }

    internal func seedIdleDragChangeCountForTesting(_ count: Int) {
        lastIdleDragChangeCount = count
    }

    // MARK: - Event Processing

    private func handleMonitorEvent(
        type: NSEvent.EventType,
        location: CGPoint,
        timestamp: TimeInterval,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard isEnabled, isRunning else { return }
        // NEVER read URLs or file data from `.drag` pasteboard (FB13520048) — only `.changeCount` & `.types`.
        let dragPasteboard = NSPasteboard(name: .drag)
        let currentDragCount = dragPasteboard.changeCount
        let hasTypes = !(dragPasteboard.types?.isEmpty ?? true)
        let hardwareLeftDown = (NSEvent.pressedMouseButtons & 1) != 0

        processEvent(
            type: type,
            location: location,
            rawTimestamp: timestamp,
            currentDragCount: currentDragCount,
            dragPasteboardHasTypes: hasTypes,
            hardwareLeftDown: hardwareLeftDown,
            modifierFlags: modifierFlags,
            startTimer: true
        )
    }

    private func processEvent(
        type: NSEvent.EventType,
        location: CGPoint,
        rawTimestamp: TimeInterval,
        currentDragCount: Int,
        dragPasteboardHasTypes: Bool,
        hardwareLeftDown: Bool,
        modifierFlags: NSEvent.ModifierFlags,
        startTimer: Bool
    ) {
        guard isEnabled else { return }

        // Always honor explicit mouse-up even if frontmost app became ignored mid-drag
        // so press/notch state never leaks.
        if type == .leftMouseUp {
            let safeTimestamp = monotonicTimestamp(for: rawTimestamp, allowResetIfIdle: false)
            handleRelease(location: location, timestamp: safeTimestamp, currentDragCount: currentDragCount)
            return
        }

        if shouldSuppressForFrontmostApp() {
            if isLeftMouseDown && isSystemDragObserved {
                updateDragActivity(false)
            }
            return
        }

        // Re-arm drag activity (e.g. Notch) once back over a non-ignored app mid-drag.
        if isLeftMouseDown && isSystemDragObserved && !lastReportedDragActive {
            updateDragActivity(true)
        }

        switch type {
        case .leftMouseDown:
            let safeTimestamp = monotonicTimestamp(for: rawTimestamp, allowResetIfIdle: true)
            lastIdleDragChangeCount = currentDragCount
            beginPress(
                initialBaseline: currentDragCount,
                currentDragCount: currentDragCount,
                dragPasteboardHasTypes: dragPasteboardHasTypes,
                location: location,
                timestamp: safeTimestamp,
                modifierFlags: modifierFlags,
                startTimer: startTimer
            )
            lastEventTimestamp = safeTimestamp
            emitSample(location: location, timestamp: safeTimestamp, isLeftDown: true, bypassRateCap: true)

        case .leftMouseDragged:
            // P0-08: Deduplicate overlapping global + local monitor callbacks arriving < 2ms & < 1pt apart.
            if isDuplicateDragEvent(location: location, rawTimestamp: rawTimestamp) {
                return
            }
            lastRawDragTimestamp = rawTimestamp
            lastRawDragLocation = location

            let safeTimestamp = monotonicTimestamp(for: rawTimestamp, allowResetIfIdle: !isLeftMouseDown)

            if !hardwareLeftDown {
                let dragObservedNow = isSystemDragObserved
                    || (currentDragCount != (isLeftMouseDown ? baselineDragPasteboardChangeCount : lastIdleDragChangeCount)
                        && dragPasteboardHasTypes)

                if dragObservedNow {
                    // P1-02: Three-Finger Drag / synthetic-drag glitch guard.
                    // Ensure late-entry drag is tracked before starting hysteresis countdown.
                    if !isLeftMouseDown {
                        beginPress(
                            initialBaseline: lastIdleDragChangeCount,
                            currentDragCount: currentDragCount,
                            dragPasteboardHasTypes: dragPasteboardHasTypes,
                            location: location,
                            timestamp: safeTimestamp,
                            modifierFlags: modifierFlags,
                            startTimer: startTimer
                        )
                    } else if currentDragCount != baselineDragPasteboardChangeCount && dragPasteboardHasTypes {
                        markSystemDragObserved(at: safeTimestamp)
                    }

                    if handleMissingHardwareDown(location: location, timestamp: safeTimestamp, currentDragCount: currentDragCount) {
                        return
                    }
                    // Still inside hysteresis window: keep drag alive and emit movement,
                    // but do NOT trigger modifier actions while button state is uncertain.
                    recordCursorMotionIfMoved(location: location, timestamp: safeTimestamp)
                    lastEventTimestamp = safeTimestamp
                    emitSample(location: location, timestamp: safeTimestamp, isLeftDown: true, bypassRateCap: false)
                    return
                } else {
                    handleRelease(location: location, timestamp: safeTimestamp, currentDragCount: currentDragCount)
                    return
                }
            }

            // Hardware button is down: clear any pending release hysteresis.
            clearMissingHardwareDownState()

            if !isLeftMouseDown {
                // Late-entry guard: if .leftMouseDown was swallowed after CoreDrag already
                // updated the drag pasteboard, compare against lastIdleDragChangeCount.
                beginPress(
                    initialBaseline: lastIdleDragChangeCount,
                    currentDragCount: currentDragCount,
                    dragPasteboardHasTypes: dragPasteboardHasTypes,
                    location: location,
                    timestamp: safeTimestamp,
                    modifierFlags: modifierFlags,
                    startTimer: startTimer
                )
            } else if currentDragCount != baselineDragPasteboardChangeCount && dragPasteboardHasTypes {
                markSystemDragObserved(at: safeTimestamp)
            }

            recordCursorMotionIfMoved(location: location, timestamp: safeTimestamp)
            lastEventTimestamp = safeTimestamp
            checkModifierTrigger(location: location, timestamp: safeTimestamp, modifierFlags: modifierFlags)
            emitSample(location: location, timestamp: safeTimestamp, isLeftDown: true, bypassRateCap: false)

        case .flagsChanged:
            guard isLeftMouseDown else { return }
            let safeTimestamp = monotonicTimestamp(for: rawTimestamp, allowResetIfIdle: false)
            if currentDragCount != baselineDragPasteboardChangeCount && dragPasteboardHasTypes {
                markSystemDragObserved(at: safeTimestamp)
            }
            checkModifierTrigger(location: location, timestamp: safeTimestamp, modifierFlags: modifierFlags)

        default:
            break
        }
    }

    private func beginPress(
        initialBaseline: Int,
        currentDragCount: Int,
        dragPasteboardHasTypes: Bool,
        location: CGPoint,
        timestamp: TimeInterval,
        modifierFlags: NSEvent.ModifierFlags,
        startTimer: Bool
    ) {
        guard !isLeftMouseDown else { return }
        isLeftMouseDown = true
        baselineDragPasteboardChangeCount = initialBaseline
        didFireModifierForCurrentPress = false
        modifierHeldAtMouseDown = isConfiguredModifierActive(modifierFlags)
        clearMissingHardwareDownState()
        lastTrackedCursorLocation = location
        lastActiveDragMotionTimestamp = timestamp

        let dragStarted = (currentDragCount != initialBaseline) && dragPasteboardHasTypes
        isSystemDragObserved = dragStarted
        if dragStarted {
            updateDragActivity(true)
        }
        if startTimer {
            startFallbackTimer()
        }
    }

    private func markSystemDragObserved(at timestamp: TimeInterval) {
        if !isSystemDragObserved {
            isSystemDragObserved = true
            lastActiveDragMotionTimestamp = timestamp
            updateDragActivity(true)
        }
    }

    private func recordCursorMotionIfMoved(location: CGPoint, timestamp: TimeInterval) {
        if let prev = lastTrackedCursorLocation {
            if hypot(location.x - prev.x, location.y - prev.y) >= 1.5 {
                lastActiveDragMotionTimestamp = timestamp
                lastTrackedCursorLocation = location
            }
        } else {
            lastTrackedCursorLocation = location
            lastActiveDragMotionTimestamp = timestamp
        }
    }

    private func isConfiguredModifierActive(_ flags: NSEvent.ModifierFlags) -> Bool {
        let activeModifiers = flags.intersection([.shift, .option, .control, .command])
        switch modifierTrigger {
        case .off:
            return false
        case .shift:
            return activeModifiers == .shift
        case .option:
            return activeModifiers == .option
        case .control:
            return activeModifiers == .control
        case .command:
            return activeModifiers == .command
        }
    }

    private func checkModifierTrigger(
        location: CGPoint,
        timestamp: TimeInterval,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard modifierTrigger != .off, let onShiftDragTrigger else { return }

        let modifierActive = isConfiguredModifierActive(modifierFlags)
        if !modifierActive {
            // Releasing the modifier clears both pre-held suppression and single-shot latch,
            // allowing a clean subsequent rising-edge trigger after cooldown.
            modifierHeldAtMouseDown = false
            didFireModifierForCurrentPress = false
            return
        }

        // P1-01: Suppress if modifier was already held before mouseDown (e.g. Shift+click range select).
        guard !modifierHeldAtMouseDown else { return }
        guard isSystemDragObserved else { return }
        // P1-02: Never trigger during uncertain release hysteresis or stale Three-Finger Drag locktail.
        guard missingHardwareDownStartTimestamp == nil else { return }
        guard (timestamp - lastActiveDragMotionTimestamp) <= dragLockModifierWindow else { return }
        guard !didFireModifierForCurrentPress else { return }
        if let lastTrigger = lastModifierTriggerTimestamp,
           (timestamp - lastTrigger) < modifierTriggerCooldown {
            return
        }

        didFireModifierForCurrentPress = true
        lastModifierTriggerTimestamp = timestamp
        onShiftDragTrigger(location)
    }

    /// Returns `true` if release hysteresis elapsed and `handleRelease` was executed.
    private func handleMissingHardwareDown(
        location: CGPoint,
        timestamp: TimeInterval,
        currentDragCount: Int
    ) -> Bool {
        if let start = missingHardwareDownStartTimestamp {
            missingHardwareDownCount += 1
            let elapsed = timestamp - start
            if missingHardwareDownCount >= 2 && elapsed >= releaseHysteresisDuration {
                handleRelease(location: location, timestamp: timestamp, currentDragCount: currentDragCount)
                return true
            }
        } else {
            missingHardwareDownStartTimestamp = timestamp
            missingHardwareDownCount = 1
        }
        return false
    }

    private func clearMissingHardwareDownState() {
        missingHardwareDownStartTimestamp = nil
        missingHardwareDownCount = 0
    }

    private func startFallbackTimer() {
        fallbackTimer?.invalidate()
        let timer = Timer(timeInterval: Self.minSampleInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleFallbackTick()
            }
        }
        timer.tolerance = 0.002
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func handleFallbackTick() {
        guard isRunning, isEnabled, isLeftMouseDown else {
            stopFallbackTimer()
            return
        }

        let now = monotonicTimestamp(for: ProcessInfo.processInfo.systemUptime, allowResetIfIdle: false)
        let location = NSEvent.mouseLocation
        let dragPasteboard = NSPasteboard(name: .drag)
        let currentDragCount = dragPasteboard.changeCount
        let hasTypes = !(dragPasteboard.types?.isEmpty ?? true)
        let hardwareLeftDown = (NSEvent.pressedMouseButtons & 1) != 0

        if !hardwareLeftDown {
            if isSystemDragObserved {
                if handleMissingHardwareDown(location: location, timestamp: now, currentDragCount: currentDragCount) {
                    return
                }
            } else {
                // Non-drag click whose .leftMouseUp was swallowed: release immediately.
                handleRelease(location: location, timestamp: now, currentDragCount: currentDragCount)
                return
            }
        } else {
            clearMissingHardwareDownState()
        }

        if shouldSuppressForFrontmostApp() {
            if isSystemDragObserved {
                updateDragActivity(false)
            }
            return
        }

        // Re-arm drag activity once back over a non-ignored app mid-drag.
        if isSystemDragObserved && !lastReportedDragActive {
            updateDragActivity(true)
        }

        if currentDragCount != baselineDragPasteboardChangeCount && hasTypes {
            markSystemDragObserved(at: now)
        }

        recordCursorMotionIfMoved(location: location, timestamp: now)

        if hardwareLeftDown {
            checkModifierTrigger(
                location: location,
                timestamp: now,
                modifierFlags: NSEvent.modifierFlags
            )
        }

        // CoreDrag (e.g. Finder/Chrome file drags) can throttle or swallow .leftMouseDragged
        // global monitor callbacks; emit fallback samples whenever no event arrived recently.
        if (now - lastEventTimestamp) >= 0.014 {
            lastEventTimestamp = now
            emitSample(location: location, timestamp: now, isLeftDown: true, bypassRateCap: true)
        }
    }

    private func handleRelease(location: CGPoint, timestamp: TimeInterval, currentDragCount: Int? = nil) {
        let wasPressed = isLeftMouseDown
        lastIdleDragChangeCount = currentDragCount ?? NSPasteboard(name: .drag).changeCount
        resetTrackingState()
        if wasPressed && isShakeSampleEnabled {
            let safeTimestamp = monotonicTimestamp(for: timestamp, allowResetIfIdle: false)
            lastEmittedSampleTimestamp = safeTimestamp
            lastEmittedSampleLocation = location
            let sample = ShakeSample(
                location: location,
                timestamp: safeTimestamp,
                isLeftButtonDown: false,
                isDragActive: false
            )
            onSample(sample)
        }
    }

    private func resetTrackingState() {
        isLeftMouseDown = false
        isSystemDragObserved = false
        didFireModifierForCurrentPress = false
        modifierHeldAtMouseDown = false
        clearMissingHardwareDownState()
        lastTrackedCursorLocation = nil
        lastActiveDragMotionTimestamp = 0
        stopFallbackTimer()
        updateDragActivity(false)
    }

    private func stopFallbackTimer() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private func updateDragActivity(_ active: Bool) {
        guard active != lastReportedDragActive else { return }
        lastReportedDragActive = active
        onDragActivityChanged?(active)
    }

    private func refreshIdleDragChangeCount() {
        lastIdleDragChangeCount = NSPasteboard(name: .drag).changeCount
    }

    private func isDuplicateDragEvent(location: CGPoint, rawTimestamp: TimeInterval) -> Bool {
        guard let prevTimestamp = lastRawDragTimestamp, let prevLoc = lastRawDragLocation else {
            return false
        }
        let dt = abs(rawTimestamp - prevTimestamp)
        guard dt < Self.duplicateEventTimeWindow else {
            return false
        }
        return hypot(location.x - prevLoc.x, location.y - prevLoc.y) < Self.duplicateEventDistanceThreshold
    }

    private func monotonicTimestamp(for rawTimestamp: TimeInterval, allowResetIfIdle: Bool) -> TimeInterval {
        guard let lastSeen = lastMonotonicTimestamp else {
            lastMonotonicTimestamp = rawTimestamp
            return rawTimestamp
        }
        if allowResetIfIdle && rawTimestamp < (lastSeen - Self.clockResetBackJumpThreshold) {
            lastMonotonicTimestamp = rawTimestamp
            lastEmittedSampleTimestamp = nil
            return rawTimestamp
        }
        let clamped = max(rawTimestamp, lastSeen)
        lastMonotonicTimestamp = clamped
        return clamped
    }

    private func emitSample(
        location: CGPoint,
        timestamp: TimeInterval,
        isLeftDown: Bool,
        bypassRateCap: Bool
    ) {
        guard isShakeSampleEnabled else {
            return
        }
        // P0-09: 120Hz rate cap on incoming 500–1000Hz high-polling mouse streams while preserving
        // rapid large-displacement turning points.
        if !bypassRateCap,
           let lastEmitted = lastEmittedSampleTimestamp,
           let prevLoc = lastEmittedSampleLocation {
            let dt = timestamp - lastEmitted
            if dt >= 0 && dt < Self.minSampleInterval {
                let dist = hypot(location.x - prevLoc.x, location.y - prevLoc.y)
                if dist < Self.rateCapBypassDistance {
                    return
                }
            }
        }

        lastEmittedSampleTimestamp = timestamp
        lastEmittedSampleLocation = location

        let dragActive = isLeftDown && isSystemDragObserved
        let sample = ShakeSample(
            location: location,
            timestamp: timestamp,
            isLeftButtonDown: isLeftDown,
            isDragActive: dragActive
        )
        onSample(sample)
    }

    private func shouldSuppressForFrontmostApp() -> Bool {
        guard !ignoredBundleIdentifiers.isEmpty || ignoreFullScreenApps else {
            return false
        }
        let info = frontmostAppProvider()
        if ignoreFullScreenApps && info.isFullScreen {
            return true
        }
        if let bundleID = info.bundleIdentifier, !bundleID.isEmpty,
           ignoredBundleIdentifiers.contains(bundleID) {
            return true
        }
        return false
    }

    private static func defaultFrontmostAppInfo() -> (bundleIdentifier: String?, isFullScreen: Bool) {
        if HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited {
            return (nil, false)
        }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let presentationOptions = NSApplication.shared.currentSystemPresentationOptions
        let isFullScreen = presentationOptions.contains(.fullScreen)
            || (presentationOptions.contains(.hideMenuBar) && presentationOptions.contains(.hideDock))
        return (bundleID, isFullScreen)
    }
}
