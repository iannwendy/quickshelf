import AppKit
import Darwin
import Foundation
import QuickShelfCore
import QuickShelfUI

@MainActor
private final class AppLifecycleDelegate: NSObject, NSApplicationDelegate {
    let coordinator = AppCoordinator()
    private let headlessIdle: Bool
    private var sigtermSource: DispatchSourceSignal?
    private var sigintSource: DispatchSourceSignal?

    init(headlessIdle: Bool = false) {
        self.headlessIdle = headlessIdle
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if headlessIdle {
            coordinator.start(installMenuBar: false, startShakeMonitor: false)
        } else {
            coordinator.start(installMenuBar: true, startShakeMonitor: true)
        }
        installSignalHandlers()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        sigtermSource?.cancel()
        sigtermSource = nil
        sigintSource?.cancel()
        sigintSource = nil
        coordinator.stop()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            NSApplication.shared.terminate(nil)
        }
        term.resume()
        sigtermSource = term

        signal(SIGINT, SIG_IGN)
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler {
            NSApplication.shared.terminate(nil)
        }
        intSource.resume()
        sigintSource = intSource
    }
}

// MARK: - Live E2E Probe (`--e2e-lifecycle-probe`)

private func currentMemoryBytes() -> (residentMB: Double, footprintMB: Double) {
    var basicInfo = mach_task_basic_info()
    var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let basicResult = withUnsafeMutablePointer(to: &basicInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
        }
    }
    let rssBytes = basicResult == KERN_SUCCESS ? Double(basicInfo.resident_size) : 0.0

    var vmInfo = task_vm_info_data_t()
    var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let vmResult = withUnsafeMutablePointer(to: &vmInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
        }
    }
    let footprintBytes = vmResult == KERN_SUCCESS ? Double(vmInfo.phys_footprint) : rssBytes

    let mb = 1024.0 * 1024.0
    return (rssBytes / mb, footprintBytes / mb)
}

@MainActor
private final class ProbeDraggingInfo: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingSource: Any?
    let draggingDestinationWindow: NSWindow?
    let draggingSourceOperationMask: NSDragOperation
    let draggingLocation: NSPoint
    let draggedImageLocation: NSPoint = .zero
    var draggedImage: NSImage? { nil }
    let draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(
        pasteboard: NSPasteboard,
        source: Any? = nil,
        window: NSWindow? = nil,
        operationMask: NSDragOperation = [.copy, .move, .generic],
        location: NSPoint = NSPoint(x: 40, y: 40)
    ) {
        self.draggingPasteboard = pasteboard
        self.draggingSource = source
        self.draggingDestinationWindow = window
        self.draggingSourceOperationMask = operationMask
        self.draggingLocation = location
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

private func makeProbePNGData() throws -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 24,
        pixelsHigh: 24,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )
    guard let rep, let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "QuickShelfProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSColor.systemTeal.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: 24, height: 24)).fill()
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "QuickShelfProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    return data
}

@MainActor
private func probeAssert(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "QuickShelfProbe", code: 100, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@MainActor
private func runE2ELifecycleProbe() -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let fm = FileManager.default
    let probeRoot = fm.temporaryDirectory.appendingPathComponent("quickshelf-probe-\(UUID().uuidString)", isDirectory: true)

    do {
        try fm.createDirectory(at: probeRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: probeRoot) }

        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        // 1. Shake detection latency + false positive check
        var t: TimeInterval = 1.0
        for i in 0..<8 {
            coordinator.handleShakeSample(
                ShakeSample(
                    location: CGPoint(x: 300 + CGFloat(i) * 40, y: 400),
                    timestamp: t,
                    isLeftButtonDown: true,
                    isDragActive: true
                ),
                visibleFrame: visibleFrame
            )
            t += 0.02
        }
        try probeAssert(coordinator.shelfManager.stores.isEmpty, "Straight drag must not trigger shelf")

        coordinator.shakeDetector.reset()
        let shakePoints: [CGPoint] = [
            CGPoint(x: 400, y: 420),
            CGPoint(x: 520, y: 420),
            CGPoint(x: 390, y: 424),
            CGPoint(x: 525, y: 422),
            CGPoint(x: 395, y: 420)
        ]
        var st: TimeInterval = 10.0
        for pt in shakePoints {
            coordinator.handleShakeSample(
                ShakeSample(location: pt, timestamp: st, isLeftButtonDown: true, isDragActive: true),
                visibleFrame: visibleFrame
            )
            st += 0.035
        }
        try probeAssert(coordinator.shelfManager.stores.count == 1, "Shake gesture should spawn 1 shelf")
        guard let shelfA = coordinator.shelfManager.orderedShelfIDs.first.flatMap({ coordinator.shelfManager.store(for: $0) }),
              let controllerA = coordinator.shelfManager.presenter(for: shelfA.id) as? ShelfWindowController else {
            try probeAssert(false, "Missing spawned ShelfWindowController")
            return 1
        }
        try probeAssert(controllerA.isPresented, "Spawned ShelfWindowController must be presented")
        try probeAssert(!controllerA.panel.isVisible && controllerA.panel.alphaValue == 0 && controllerA.panel.ignoresMouseEvents, "Headless shelf must not show on desktop")

        // 2. Multi-shelf + 4 content types + Vietnamese filenames
        let shelfB = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 700, y: 500),
            visibleFrame: visibleFrame
        )
        guard let controllerB = coordinator.shelfManager.presenter(for: shelfB.id) as? ShelfWindowController else {
            try probeAssert(false, "Missing Shelf B controller")
            return 1
        }
        try probeAssert(controllerB.isPresented, "Shelf B controller must be presented")
        try probeAssert(coordinator.shelfManager.stores.count == 2, "Expected 2 simultaneous shelves")

        let vnFile = probeRoot.appendingPathComponent("Tài liệu thử nghiệm #1 %20 'trích dẫn'.txt")
        let vnData = Data("Nội dung tiếng Việt nguyên vẹn 100%".utf8)
        try vnData.write(to: vnFile)

        let subDir = probeRoot.appendingPathComponent("Thư mục con", isDirectory: true)
        try fm.createDirectory(at: subDir, withIntermediateDirectories: true)

        // Drop File + Folder into Shelf A via real NSPasteboard
        let pbFiles = NSPasteboard.withUniqueName()
        defer { pbFiles.releaseGlobally() }
        pbFiles.clearContents()
        pbFiles.writeObjects([vnFile as NSURL, subDir as NSURL])
        let dropFilesInfo = ProbeDraggingInfo(pasteboard: pbFiles, window: controllerA.panel)
        try probeAssert(controllerA.dropView.draggingEntered(dropFilesInfo) == .copy, "Shelf A should accept files")
        try probeAssert(controllerA.dropView.performDragOperation(dropFilesInfo), "Shelf A file drop failed")
        try probeAssert(shelfA.items.count == 2, "Shelf A should contain 2 file/folder items")
        try probeAssert(shelfB.items.isEmpty, "Shelf B must remain unaffected by Shelf A drop")

        // Self-drop rejection check (both via draggingSource and via pasteboard source ID)
        let pbSelf = NSPasteboard.withUniqueName()
        defer { pbSelf.releaseGlobally() }
        pbSelf.clearContents()
        pbSelf.setString("Self-drop text", forType: .string)
        pbSelf.setString(shelfA.id.uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
        let selfBySource = ProbeDraggingInfo(pasteboard: pbFiles, source: controllerA.dropView, window: controllerA.panel)
        try probeAssert(controllerA.dropView.draggingEntered(selfBySource) == [], "Self-drop via draggingSource must be rejected")
        let selfByPasteboard = ProbeDraggingInfo(pasteboard: pbSelf, source: nil, window: controllerA.panel)
        try probeAssert(controllerA.dropView.draggingEntered(selfByPasteboard) == [], "Self-drop via pasteboard source ID must be rejected")

        // Drop Text, Image, URL into Shelf B via real NSPasteboard
        let pbText = NSPasteboard.withUniqueName()
        defer { pbText.releaseGlobally() }
        pbText.clearContents()
        pbText.setString("Ghi chú tiếng Việt đa dòng\nDòng thứ hai", forType: .string)
        try probeAssert(controllerB.dropView.performDragOperation(ProbeDraggingInfo(pasteboard: pbText, window: controllerB.panel)), "Text drop failed")

        let pngData = try makeProbePNGData()
        let pbImage = NSPasteboard.withUniqueName()
        defer { pbImage.releaseGlobally() }
        pbImage.clearContents()
        let imgItem = NSPasteboardItem()
        imgItem.setData(pngData, forType: .png)
        pbImage.writeObjects([imgItem])
        try probeAssert(controllerB.dropView.performDragOperation(ProbeDraggingInfo(pasteboard: pbImage, window: controllerB.panel)), "Image drop failed")

        let pbURL = NSPasteboard.withUniqueName()
        defer { pbURL.releaseGlobally() }
        pbURL.clearContents()
        let urlItem = NSPasteboardItem()
        urlItem.setString("https://example.com/quickshelf", forType: .URL)
        urlItem.setString("QuickShelf Link", forType: NSPasteboard.PasteboardType("public.url-name"))
        pbURL.writeObjects([urlItem])
        try probeAssert(controllerB.dropView.performDragOperation(ProbeDraggingInfo(pasteboard: pbURL, window: controllerB.panel)), "URL drop failed")
        try probeAssert(shelfB.items.count == 3, "Shelf B should contain text + image + url items")

        // Verify DragPayloadBuilder + image file promise + headless drag-out preparation/completion
        let prepB = DragPayloadBuilder.prepareDragOut(
            items: shelfB.items,
            sourceShelfID: shelfB.id,
            promiseDelegate: controllerB.dropView
        )
        guard case .ready(let writersB, _) = prepB else {
            try probeAssert(false, "Expected Shelf B drag-out ready")
            return 1
        }
        try probeAssert(writersB.count == 3, "Expected exactly 1 writer per ShelfItem")
        if let promiseWriter = writersB.compactMap({ $0 as? QuickShelfImagePromiseProvider }).first {
            let promisedOut = probeRoot.appendingPathComponent("promised_out.png")
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var writeError: Error?
            controllerB.dropView.filePromiseProvider(promiseWriter, writePromiseTo: promisedOut) { err in
                writeError = err
                sem.signal()
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            _ = sem.wait(timeout: .now() + 2.0)
            try probeAssert(writeError == nil && fm.fileExists(atPath: promisedOut.path), "Image promise write failed")
        }

        let dragEventA = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: controllerA.panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )!
        let firstItemID = shelfA.items[0].id
        let headlessSession = controllerA.dropView.beginDragOut(for: [firstItemID], event: dragEventA)
        try probeAssert(headlessSession == nil, "Headless beginDragOut must not invoke CoreDrag")
        try probeAssert(controllerA.dropView.lastPreparedDragOutItemIDs == [firstItemID], "beginDragOut must record prepared item IDs")
        try probeAssert(controllerA.dropView.allowedOperationMask(for: .outsideApplication) == [.copy, .generic], "Outside operation mask mismatch")
        try probeAssert(controllerA.dropView.allowedOperationMask(for: .withinApplication) == [.copy, .move], "Within-app operation mask mismatch")

        // Cancelled drag-out leaves item on shelf and file intact on disk
        controllerA.dropView.handleDragOutCompletion(for: [firstItemID], operation: [])
        try probeAssert(shelfA.items.count == 2, "Cancelled drag-out must keep item on shelf")
        try probeAssert(fm.fileExists(atPath: vnFile.path), "Original file must stay on disk after cancel")

        // Completed drag-out removes item from shelf while preserving original disk file
        controllerA.dropView.handleDragOutCompletion(for: [firstItemID], operation: .copy)
        try probeAssert(shelfA.items.count == 1, "Completed drag-out must remove item from shelf")
        try probeAssert(fm.fileExists(atPath: vnFile.path), "Original file must never be deleted on drag-out completion")
        let actualVNData = try Data(contentsOf: vnFile)
        try probeAssert(actualVNData == vnData, "Original file bytes must stay untouched")

        // Missing file edge case
        let missingFile = probeRoot.appendingPathComponent("will-disappear.txt")
        try Data("temp".utf8).write(to: missingFile)
        let missingPB = NSPasteboard.withUniqueName()
        defer { missingPB.releaseGlobally() }
        missingPB.clearContents()
        missingPB.writeObjects([missingFile as NSURL])
        try probeAssert(controllerA.dropView.performDragOperation(ProbeDraggingInfo(pasteboard: missingPB, window: controllerA.panel)), "Missing-file prep drop failed")
        try fm.removeItem(at: missingFile)
        let missingEvent = NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: 20, y: 20),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: controllerA.panel.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )!
        let missingSession = controllerA.dropView.beginDragOut(for: shelfA.items.map(\.id), event: missingEvent)
        try probeAssert(missingSession == nil, "Missing file drag-out must abort cleanly")
        try probeAssert(controllerA.dropView.lastValidationError != nil, "Missing file must show validation error")

        coordinator.shelfManager.closeAllShelves()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))

        // 3. 250 open/close cycles + weak deallocation + RSS stability
        let memBefore = currentMemoryBytes()
        weak var lastWeakController: ShelfWindowController?
        weak var lastWeakPanel: ShelfPanel?

        for cycle in 0..<250 {
            autoreleasepool {
                let store = coordinator.shelfManager.openShelf(
                    reason: cycle.isMultiple(of: 2) ? .shake : .manual,
                    cursorLocation: CGPoint(x: 500, y: 500),
                    visibleFrame: visibleFrame
                )
                store.append(payloads: [
                    .text(TextPayload(plainText: "Cycle item \(cycle)")),
                    .url(URLPayload(url: URL(string: "https://example.com/\(cycle)")!, title: "Cycle \(cycle)"))
                ])
                if let controller = coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController {
                    controller.handleDropViewUpdate()
                    lastWeakController = controller
                    lastWeakPanel = controller.panel
                }
                coordinator.shelfManager.closeShelf(id: store.id)
            }
            if cycle % 25 == 0 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
            }
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        try probeAssert(coordinator.shelfManager.stores.isEmpty, "All cycle shelves must be closed")
        try probeAssert(lastWeakController == nil, "ShelfWindowController leaked across close cycle")
        try probeAssert(lastWeakPanel == nil, "ShelfPanel leaked across close cycle")

        let memAfter = currentMemoryBytes()
        let rssDeltaMB = memAfter.residentMB - memBefore.residentMB
        let footprintDeltaMB = memAfter.footprintMB - memBefore.footprintMB
        print(
            String(
                format: "E2E_PROBE_OK cycles=250 rss_before=%.2fMB rss_after=%.2fMB rss_delta=%.2fMB footprint_before=%.2fMB footprint_after=%.2fMB footprint_delta=%.2fMB",
                memBefore.residentMB,
                memAfter.residentMB,
                rssDeltaMB,
                memBefore.footprintMB,
                memAfter.footprintMB,
                footprintDeltaMB
            )
        )
        try probeAssert(rssDeltaMB < 45.0, "RSS grew excessively across 250 cycles: \(rssDeltaMB) MB")
        try probeAssert(memAfter.residentMB < 160.0, "RSS exceeded cap: \(memAfter.residentMB) MB")
        return 0
    } catch {
        fputs("E2E_PROBE_FAILED: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    if CommandLine.arguments.contains("--e2e-lifecycle-probe") {
        let code = runE2ELifecycleProbe()
        exit(code)
    }

    let headlessIdle = CommandLine.arguments.contains("--headless-idle-probe")
    let app = NSApplication.shared
    app.setActivationPolicy(headlessIdle ? .prohibited : .accessory)
    let delegate = AppLifecycleDelegate(headlessIdle: headlessIdle)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
