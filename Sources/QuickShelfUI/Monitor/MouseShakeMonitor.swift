import AppKit
import Foundation
import QuickShelfCore

@MainActor
public final class MouseShakeMonitor {
    public var isEnabled: Bool = true {
        didSet {
            if !isEnabled {
                resetTrackingState()
            }
        }
    }

    public var isShiftTriggerEnabled: Bool = true {
        didSet {
            if !isShiftTriggerEnabled {
                didFireShiftForCurrentPress = false
            }
        }
    }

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
    private var lastEventTimestamp: TimeInterval = 0
    private var didFireShiftForCurrentPress = false
    private var lastShiftTriggerTimestamp: TimeInterval = 0
    private let shiftTriggerCooldown: TimeInterval = 0.85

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
        lastIdleDragChangeCount = NSPasteboard(name: .drag).changeCount

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]

        globalMonitorToken = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let eventType = event.type
            let timestamp = event.timestamp > 0 ? event.timestamp : ProcessInfo.processInfo.systemUptime
            let location = NSEvent.mouseLocation
            let shiftDown = event.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.shift)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleMonitorEvent(
                        type: eventType,
                        location: location,
                        timestamp: timestamp,
                        shiftDown: shiftDown
                    )
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.handleMonitorEvent(
                            type: eventType,
                            location: location,
                            timestamp: timestamp,
                            shiftDown: shiftDown
                        )
                    }
                }
            }
        }

        localMonitorToken = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let eventType = event.type
            let timestamp = event.timestamp > 0 ? event.timestamp : ProcessInfo.processInfo.systemUptime
            let location = NSEvent.mouseLocation
            let shiftDown = event.modifierFlags.contains(.shift) || NSEvent.modifierFlags.contains(.shift)
            self?.handleMonitorEvent(
                type: eventType,
                location: location,
                timestamp: timestamp,
                shiftDown: shiftDown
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
    }

    internal func processSyntheticEventForTesting(
        type: NSEvent.EventType,
        location: CGPoint,
        timestamp: TimeInterval,
        dragPasteboardChangeCount: Int,
        hardwareLeftDown: Bool = true,
        shiftDown: Bool = false
    ) {
        guard isEnabled else { return }
        switch type {
        case .leftMouseDown:
            beginPress(initialBaseline: dragPasteboardChangeCount, currentDragCount: dragPasteboardChangeCount, startTimer: false)
            lastEventTimestamp = timestamp
            emitSample(location: location, timestamp: timestamp, isLeftDown: true)

        case .leftMouseDragged:
            guard hardwareLeftDown else {
                handleRelease(location: location, timestamp: timestamp, currentDragCount: dragPasteboardChangeCount)
                return
            }
            if !isLeftMouseDown {
                // Late entry: compare against lastIdleDragChangeCount so an already-incremented
                // drag pasteboard is immediately recognized as an active system drag.
                beginPress(initialBaseline: lastIdleDragChangeCount, currentDragCount: dragPasteboardChangeCount, startTimer: false)
            } else if dragPasteboardChangeCount != baselineDragPasteboardChangeCount {
                isSystemDragObserved = true
            }
            lastEventTimestamp = timestamp
            checkShiftTrigger(location: location, timestamp: timestamp, shiftDown: shiftDown)
            emitSample(location: location, timestamp: timestamp, isLeftDown: true)

        case .leftMouseUp:
            handleRelease(location: location, timestamp: timestamp, currentDragCount: dragPasteboardChangeCount)

        default:
            break
        }
    }

    internal func seedIdleDragChangeCountForTesting(_ count: Int) {
        lastIdleDragChangeCount = count
    }

    private func handleMonitorEvent(
        type: NSEvent.EventType,
        location: CGPoint,
        timestamp: TimeInterval,
        shiftDown: Bool
    ) {
        guard isEnabled, isRunning else { return }
        let currentDragCount = NSPasteboard(name: .drag).changeCount

        switch type {
        case .leftMouseDown:
            lastIdleDragChangeCount = currentDragCount
            beginPress(initialBaseline: currentDragCount, currentDragCount: currentDragCount, startTimer: true)
            lastEventTimestamp = timestamp
            emitSample(location: location, timestamp: timestamp, isLeftDown: true)

        case .leftMouseDragged:
            let hardwareLeftDown = (NSEvent.pressedMouseButtons & 1) != 0
            guard hardwareLeftDown else {
                handleRelease(location: location, timestamp: timestamp, currentDragCount: currentDragCount)
                return
            }
            if !isLeftMouseDown {
                // Late-entry guard: if .leftMouseDown was swallowed after CoreDrag already
                // updated the drag pasteboard, compare against lastIdleDragChangeCount.
                beginPress(initialBaseline: lastIdleDragChangeCount, currentDragCount: currentDragCount, startTimer: true)
            } else if currentDragCount != baselineDragPasteboardChangeCount {
                isSystemDragObserved = true
            }
            lastEventTimestamp = timestamp
            checkShiftTrigger(location: location, timestamp: timestamp, shiftDown: shiftDown)
            emitSample(location: location, timestamp: timestamp, isLeftDown: true)

        case .leftMouseUp:
            handleRelease(location: location, timestamp: timestamp, currentDragCount: currentDragCount)

        default:
            break
        }
    }

    private func beginPress(initialBaseline: Int, currentDragCount: Int, startTimer: Bool) {
        guard !isLeftMouseDown else { return }
        isLeftMouseDown = true
        baselineDragPasteboardChangeCount = initialBaseline
        isSystemDragObserved = (currentDragCount != initialBaseline)
        didFireShiftForCurrentPress = false
        if startTimer {
            startFallbackTimer()
        }
    }

    private func refreshSystemDragState() {
        let currentDragCount = NSPasteboard(name: .drag).changeCount
        if currentDragCount != baselineDragPasteboardChangeCount {
            isSystemDragObserved = true
        }
    }

    private func checkShiftTrigger(location: CGPoint, timestamp: TimeInterval, shiftDown: Bool) {
        guard isShiftTriggerEnabled, isSystemDragObserved, let onShiftDragTrigger else { return }
        if !shiftDown {
            didFireShiftForCurrentPress = false
            return
        }
        guard !didFireShiftForCurrentPress else { return }
        guard (timestamp - lastShiftTriggerTimestamp) >= shiftTriggerCooldown else { return }
        didFireShiftForCurrentPress = true
        lastShiftTriggerTimestamp = timestamp
        onShiftDragTrigger(location)
    }

    private func startFallbackTimer() {
        fallbackTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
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

        let now = ProcessInfo.processInfo.systemUptime
        let location = NSEvent.mouseLocation
        let currentDragCount = NSPasteboard(name: .drag).changeCount

        if (NSEvent.pressedMouseButtons & 1) == 0 {
            // CoreDrag frequently swallows .leftMouseUp; release cleanly on fallback poll.
            handleRelease(location: location, timestamp: now, currentDragCount: currentDragCount)
            return
        }

        if currentDragCount != baselineDragPasteboardChangeCount {
            isSystemDragObserved = true
        }

        checkShiftTrigger(
            location: location,
            timestamp: now,
            shiftDown: NSEvent.modifierFlags.contains(.shift)
        )

        // CoreDrag (e.g. Finder/Chrome file drags) can throttle or swallow .leftMouseDragged
        // global monitor callbacks; emit fallback samples whenever no event arrived recently.
        if (now - lastEventTimestamp) >= 0.014 {
            lastEventTimestamp = now
            emitSample(location: location, timestamp: now, isLeftDown: true)
        }
    }

    private func handleRelease(location: CGPoint, timestamp: TimeInterval, currentDragCount: Int? = nil) {
        let wasPressed = isLeftMouseDown
        lastIdleDragChangeCount = currentDragCount ?? NSPasteboard(name: .drag).changeCount
        resetTrackingState()
        if wasPressed {
            let sample = ShakeSample(
                location: location,
                timestamp: timestamp,
                isLeftButtonDown: false,
                isDragActive: false
            )
            onSample(sample)
        }
    }

    private func resetTrackingState() {
        isLeftMouseDown = false
        isSystemDragObserved = false
        didFireShiftForCurrentPress = false
        stopFallbackTimer()
    }

    private func stopFallbackTimer() {
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    private func emitSample(location: CGPoint, timestamp: TimeInterval, isLeftDown: Bool) {
        let dragActive = isLeftDown && isSystemDragObserved
        let sample = ShakeSample(
            location: location,
            timestamp: timestamp,
            isLeftButtonDown: isLeftDown,
            isDragActive: dragActive
        )
        onSample(sample)
    }
}
