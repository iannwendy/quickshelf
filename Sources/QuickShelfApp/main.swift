import AppKit
import Darwin
import Foundation
import PDFKit
import QuartzCore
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !headlessIdle else { return false }
        coordinator.showSettings(tab: .general)
        return true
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

// MARK: - Shared Probe Utilities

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

private final class LockedAsyncResultBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var result: Result<Value, Error>?

    func finish(_ value: Result<Value, Error>) {
        lock.lock()
        result = value
        completed = true
        lock.unlock()
    }

    func snapshot() -> (completed: Bool, result: Result<Value, Error>?) {
        lock.lock()
        defer { lock.unlock() }
        return (completed, result)
    }
}

@MainActor
private func drainRunLoop(for duration: TimeInterval) {
    let deadline = Date(timeIntervalSinceNow: duration)
    while Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
}

@MainActor
private func waitForAsyncBox<Value: Sendable>(
    _ box: LockedAsyncResultBox<Value>,
    timeout: TimeInterval = 5.0,
    timeoutMessage: String
) throws -> Value {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        let state = box.snapshot()
        if state.completed, let result = state.result {
            return try result.get()
        }
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
    throw NSError(domain: "QuickShelfProbe", code: 101, userInfo: [NSLocalizedDescriptionKey: timeoutMessage])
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

private func makeSyntheticPhotoPNGData(width: Int = 320, height: Int = 220, variant: Int = 0) throws -> Data {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "QuickShelfProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }

    let rect = NSRect(x: 0, y: 0, width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx

    if variant == 0 {
        // Warm sunset landscape
        let sky = NSGradient(colors: [
            NSColor(srgbRed: 0.16, green: 0.22, blue: 0.48, alpha: 1.0),
            NSColor(srgbRed: 0.85, green: 0.38, blue: 0.36, alpha: 1.0),
            NSColor(srgbRed: 0.99, green: 0.78, blue: 0.42, alpha: 1.0)
        ])
        sky?.draw(in: rect, angle: -90)

        // Golden sun
        let sunSize = CGFloat(min(width, height)) * 0.28
        let sunRect = NSRect(
            x: rect.width * 0.62 - sunSize * 0.5,
            y: rect.height * 0.44,
            width: sunSize,
            height: sunSize
        )
        NSColor(srgbRed: 1.0, green: 0.95, blue: 0.72, alpha: 0.96).setFill()
        NSBezierPath(ovalIn: sunRect).fill()

        // Mountain silhouette
        let mountain = NSBezierPath()
        mountain.move(to: NSPoint(x: 0, y: rect.height * 0.34))
        mountain.line(to: NSPoint(x: rect.width * 0.28, y: rect.height * 0.58))
        mountain.line(to: NSPoint(x: rect.width * 0.54, y: rect.height * 0.38))
        mountain.line(to: NSPoint(x: rect.width * 0.82, y: rect.height * 0.52))
        mountain.line(to: NSPoint(x: rect.width, y: rect.height * 0.32))
        mountain.line(to: NSPoint(x: rect.width, y: 0))
        mountain.line(to: NSPoint(x: 0, y: 0))
        mountain.close()
        NSColor(srgbRed: 0.14, green: 0.15, blue: 0.28, alpha: 0.92).setFill()
        mountain.fill()

        // Water reflection band
        let waterRect = NSRect(x: 0, y: 0, width: rect.width, height: rect.height * 0.26)
        let water = NSGradient(colors: [
            NSColor(srgbRed: 0.12, green: 0.20, blue: 0.36, alpha: 1.0),
            NSColor(srgbRed: 0.24, green: 0.36, blue: 0.54, alpha: 1.0)
        ])
        water?.draw(in: waterRect, angle: 90)
    } else {
        // Modern UI graphic card
        let bg = NSGradient(colors: [
            NSColor(srgbRed: 0.10, green: 0.54, blue: 0.88, alpha: 1.0),
            NSColor(srgbRed: 0.38, green: 0.28, blue: 0.84, alpha: 1.0)
        ])
        bg?.draw(in: rect, angle: -35)

        let cardRect = rect.insetBy(dx: rect.width * 0.14, dy: rect.height * 0.16)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 16, yRadius: 16)
        NSColor.white.withAlphaComponent(0.92).setFill()
        cardPath.fill()

        let bar1 = NSRect(x: cardRect.minX + 18, y: cardRect.maxY - 34, width: cardRect.width * 0.52, height: 12)
        NSColor(srgbRed: 0.22, green: 0.44, blue: 0.92, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: bar1, xRadius: 6, yRadius: 6).fill()

        let bar2 = NSRect(x: cardRect.minX + 18, y: cardRect.maxY - 56, width: cardRect.width * 0.76, height: 9)
        NSColor(srgbRed: 0.72, green: 0.76, blue: 0.84, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: bar2, xRadius: 4.5, yRadius: 4.5).fill()

        let bar3 = NSRect(x: cardRect.minX + 18, y: cardRect.maxY - 74, width: cardRect.width * 0.64, height: 9)
        NSColor(srgbRed: 0.80, green: 0.84, blue: 0.90, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: bar3, xRadius: 4.5, yRadius: 4.5).fill()
    }

    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "QuickShelfProbe", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    return data
}

private func makeSyntheticMultiPagePDF(at url: URL, pageCount: Int = 4) throws {
    let document = PDFDocument()
    for pageIndex in 0..<pageCount {
        let size = NSSize(width: 420, height: 560)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
            continue
        }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()

        let headerBar = NSRect(x: 28, y: size.height - 76, width: size.width - 56, height: 42)
        NSColor(srgbRed: 0.12, green: 0.44, blue: 0.88, alpha: 1.0).setFill()
        NSBezierPath(roundedRect: headerBar, xRadius: 8, yRadius: 8).fill()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        NSString(string: "QuickShelf Q4 Report — Page \(pageIndex + 1)").draw(
            at: NSPoint(x: 42, y: size.height - 64),
            withAttributes: titleAttrs
        )

        for line in 0..<8 {
            let lineWidth = (line == 7) ? 210.0 : (size.width - 68)
            let lineRect = NSRect(x: 34, y: size.height - 120 - CGFloat(line) * 26, width: lineWidth, height: 10)
            NSColor(white: 0.86, alpha: 1.0).setFill()
            NSBezierPath(roundedRect: lineRect, xRadius: 4, yRadius: 4).fill()
        }
        NSGraphicsContext.restoreGraphicsState()

        let img = NSImage(size: size)
        img.addRepresentation(rep)
        if let page = PDFPage(image: img) {
            document.insert(page, at: document.pageCount)
        }
    }
    guard document.write(to: url) else {
        throw NSError(domain: "QuickShelfProbe", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to write synthetic PDF"])
    }
}

@MainActor
private func probeAssert(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "QuickShelfProbe", code: 100, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// MARK: - Live E2E Probe (`--e2e-lifecycle-probe`)

@MainActor
private func runE2ELifecycleProbe() -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let fm = FileManager.default
    let probeRoot = fm.temporaryDirectory.appendingPathComponent("quickshelf-probe-\(UUID().uuidString)", isDirectory: true)
    let suiteName = "com.quickshelf.e2e-probe.\(UUID().uuidString)"
    let probeDefaults = UserDefaults(suiteName: suiteName)!

    do {
        try fm.createDirectory(at: probeRoot, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: probeRoot)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        let historyURL = probeRoot.appendingPathComponent("history.json")
        let settingsStore = ShelfSettingsStore(userDefaults: probeDefaults)
        let historyStore = ShelfHistoryStore(storageURL: historyURL, maxRecentCount: 10)

        let visibleFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let coordinator = AppCoordinator(
            shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true),
            settingsStore: settingsStore,
            historyStore: historyStore
        )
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

        // Verify NSFilePromiseReceiver types are registered on ShelfDropView (P0-03)
        let registeredDropTypes = Set(controllerA.dropView.registeredDraggedTypes)
        for promiseType in NSFilePromiseReceiver.readableDraggedTypes {
            try probeAssert(
                registeredDropTypes.contains(NSPasteboard.PasteboardType(promiseType)),
                "ShelfDropView missing NSFilePromiseReceiver type: \(promiseType)"
            )
        }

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

        let pngData = try makeSyntheticPhotoPNGData(width: 96, height: 64, variant: 0)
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

        // Verify DragPayloadBuilder + off-main image file promise using RunLoop-safe wait (P0-04, P0-14)
        let prepB = DragPayloadBuilder.prepareDragOut(
            items: shelfB.items,
            sourceShelfID: shelfB.id,
            promiseDelegate: nil,
            materializeVirtualFilesDirectory: probeRoot.appendingPathComponent("drag-temp", isDirectory: true)
        )
        guard case .ready(let writersB, _) = prepB else {
            try probeAssert(false, "Expected Shelf B drag-out ready")
            return 1
        }
        try probeAssert(writersB.count == 3, "Expected exactly 1 writer per ShelfItem")
        if let promiseWriter = writersB.compactMap({ $0 as? QuickShelfImagePromiseProvider }).first,
           let delegate = promiseWriter.delegate {
            let queue = delegate.operationQueue?(for: promiseWriter)
            try probeAssert(queue !== OperationQueue.main, "Image promise delegate must run off OperationQueue.main")
            let promisedOut = probeRoot.appendingPathComponent("promised_out.png")
            let box = LockedAsyncResultBox<Bool>()
            nonisolated(unsafe) let promiseDelegate = delegate
            let writeBlock: @Sendable () -> Void = {
                promiseDelegate.filePromiseProvider(promiseWriter, writePromiseTo: promisedOut) { err in
                    if let err {
                        box.finish(.failure(err))
                    } else {
                        box.finish(.success(true))
                    }
                }
            }
            if let queue {
                queue.addOperation(writeBlock)
            } else {
                writeBlock()
            }
            _ = try waitForAsyncBox(box, timeout: 2.0, timeoutMessage: "Timed out waiting for image promise write")
            try probeAssert(fm.fileExists(atPath: promisedOut.path), "Image promise output file missing")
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
        // Section 4 Delta #3 (P0-06): outsideApplication includes .move by default
        try probeAssert(controllerA.dropView.allowedOperationMask(for: .outsideApplication) == [.copy, .move, .generic], "Outside operation mask mismatch")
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

        // 3. Settings persistence & History snapshot restore
        settingsStore.update {
            $0.defaultShelfColor = .purple
            $0.shakeSensitivity = .high
        }
        let reloadedSettings = ShelfSettingsStore(userDefaults: probeDefaults)
        try probeAssert(reloadedSettings.settings.defaultShelfColor == .purple, "Settings color failed to persist")
        try probeAssert(reloadedSettings.settings.shakeSensitivity == .high, "Settings sensitivity failed to persist")

        coordinator.shelfManager.closeAllShelves()
        drainRunLoop(for: 0.02)
        try probeAssert(!historyStore.recentShelves.isEmpty, "Closing populated shelves must record Recent Shelves")
        let restoredShelf = coordinator.reopenLastClosedShelf(cursorLocation: CGPoint(x: 400, y: 400), visibleFrame: visibleFrame)
        try probeAssert(restoredShelf != nil && !(restoredShelf?.items.isEmpty ?? true), "Reopening last closed shelf must restore items")
        coordinator.shelfManager.closeAllShelves()
        drainRunLoop(for: 0.02)

        // 4. Offline Quick Actions probe (ZIP, Merge PDF, Image Resize, Metadata) — strictly RunLoop-drained
        let actionDir = probeRoot.appendingPathComponent("actions", isDirectory: true)
        try fm.createDirectory(at: actionDir, withIntermediateDirectories: true)
        let sampleImgURL = actionDir.appendingPathComponent("sample.png")
        try makeSyntheticPhotoPNGData(width: 240, height: 160, variant: 0).write(to: sampleImgURL)
        let samplePDFURL = actionDir.appendingPathComponent("sample.pdf")
        try makeSyntheticMultiPagePDF(at: samplePDFURL, pageCount: 2)

        let imgShelfItem = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: sampleImgURL)))
        let pdfShelfItem = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: samplePDFURL)))

        let actionsBox = LockedAsyncResultBox<Int>()
        Task.detached {
            do {
                let zipRes = try await ZipCompressionAction.compress(
                    items: [imgShelfItem, pdfShelfItem],
                    archiveBaseName: "ProbeArchive",
                    destinationDirectory: actionDir
                )
                let pdfRes = try await PDFMergeAction.merge(
                    items: [pdfShelfItem, imgShelfItem],
                    outputBaseName: "ProbeMerged",
                    destinationDirectory: actionDir
                )
                let resizeRes = try await ImageProcessingAction.resize(
                    items: [imgShelfItem],
                    options: ImageResizeOptions(preset: .percent50, outputDirectory: actionDir)
                )
                let meta = await FileMetadataInspector.inspect(item: pdfShelfItem)
                let totalOutputs = zipRes.outputURLs.count + pdfRes.outputURLs.count + resizeRes.outputURLs.count
                if totalOutputs >= 3 && meta.pdfPageCount == 2 {
                    actionsBox.finish(.success(totalOutputs))
                } else {
                    actionsBox.finish(.failure(NSError(domain: "QuickShelfProbe", code: 102, userInfo: [NSLocalizedDescriptionKey: "Quick Actions produced unexpected outputs"])))
                }
            } catch {
                actionsBox.finish(.failure(error))
            }
        }
        let actionOutputCount = try waitForAsyncBox(actionsBox, timeout: 10.0, timeoutMessage: "Quick Actions probe timed out")
        try probeAssert(actionOutputCount >= 3, "Expected >= 3 Quick Action output files")

        // 5. 250 open/close cycles + weak deallocation + RSS stability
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
        drainRunLoop(for: 0.05)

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

// MARK: - Offscreen Visual QA Renderer (`--render-visual-qa <outdir>`)

@MainActor
private final class VisualQABackdropCanvas: NSView {
    let isDark: Bool
    var shadowFrames: [(rect: CGRect, radius: CGFloat)] = []

    init(size: NSSize, isDark: Bool) {
        self.isDark = isDark
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let colors: [NSColor]
        if isDark {
            colors = [
                NSColor(srgbRed: 0.07, green: 0.09, blue: 0.18, alpha: 1.0),
                NSColor(srgbRed: 0.13, green: 0.14, blue: 0.27, alpha: 1.0),
                NSColor(srgbRed: 0.18, green: 0.13, blue: 0.28, alpha: 1.0)
            ]
        } else {
            colors = [
                NSColor(srgbRed: 0.78, green: 0.87, blue: 0.96, alpha: 1.0),
                NSColor(srgbRed: 0.92, green: 0.90, blue: 0.94, alpha: 1.0),
                NSColor(srgbRed: 0.97, green: 0.91, blue: 0.85, alpha: 1.0)
            ]
        }
        NSGradient(colors: colors)?.draw(in: bounds, angle: -40)

        // Subtle wallpaper depth accents so frosted glass transparency is clearly legible
        NSGraphicsContext.saveGraphicsState()
        let orb1 = NSRect(x: bounds.width * 0.08, y: bounds.height * 0.55, width: bounds.width * 0.36, height: bounds.height * 0.36)
        (isDark
            ? NSColor(srgbRed: 0.25, green: 0.45, blue: 0.95, alpha: 0.16)
            : NSColor(srgbRed: 0.40, green: 0.66, blue: 0.98, alpha: 0.22)).setFill()
        NSBezierPath(ovalIn: orb1).fill()

        let orb2 = NSRect(x: bounds.width * 0.62, y: bounds.height * 0.12, width: bounds.width * 0.34, height: bounds.height * 0.34)
        (isDark
            ? NSColor(srgbRed: 0.78, green: 0.32, blue: 0.72, alpha: 0.15)
            : NSColor(srgbRed: 0.98, green: 0.68, blue: 0.52, alpha: 0.24)).setFill()
        NSBezierPath(ovalIn: orb2).fill()

        // Draw authentic floating panel drop shadows behind cards
        for item in shadowFrames {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.50 : 0.22)
            shadow.shadowBlurRadius = isDark ? 24 : 18
            shadow.shadowOffset = NSSize(width: 0, height: -8)
            shadow.set()
            NSColor.black.withAlphaComponent(0.01).setFill()
            NSBezierPath(roundedRect: item.rect, xRadius: item.radius, yRadius: item.radius).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

@MainActor
private func findAmbiguousLayoutView(in view: NSView, path: String = "") -> String? {
    let nodeName = path.isEmpty ? "\(type(of: view))" : "\(path) > \(type(of: view))"
    if view.hasAmbiguousLayout {
        return "\(nodeName) frame=\(view.frame)"
    }
    for subview in view.subviews {
        if let found = findAmbiguousLayoutView(in: subview, path: nodeName) {
            return found
        }
    }
    return nil
}

@MainActor
private func propagateEffectiveAppearance(in view: NSView) {
    view.viewDidChangeEffectiveAppearance()
    for subview in view.subviews {
        propagateEffectiveAppearance(in: subview)
    }
}

@MainActor
private func enableOffscreenPreviewModeRecursively(in view: NSView) {
    if let surface = view as? ShelfSurfaceView {
        surface.offscreenPreviewMode = true
    }
    if let toast = view as? ShelfToastBanner {
        toast.offscreenPreviewMode = true
    }
    for subview in view.subviews {
        enableOffscreenPreviewModeRecursively(in: subview)
    }
}

@MainActor
private func setLayerContentsScaleRecursively(_ layer: CALayer, scale: CGFloat) {
    layer.contentsScale = scale
    if let sublayers = layer.sublayers {
        for sub in sublayers {
            setLayerContentsScaleRecursively(sub, scale: scale)
        }
    }
}

@MainActor
private func prepareLayersForOffscreenComposite(in view: NSView, scale: CGFloat) {
    view.wantsLayer = true
    if let layer = view.layer {
        setLayerContentsScaleRecursively(layer, scale: scale)
    }
    for subview in view.subviews {
        prepareLayersForOffscreenComposite(in: subview, scale: scale)
    }
}

@MainActor
private func renderCanvasToPNG(
    canvas: NSView,
    appearance: NSAppearance,
    sceneName: String,
    outputURL: URL
) throws {
    canvas.appearance = appearance
    enableOffscreenPreviewModeRecursively(in: canvas)

    let size = canvas.bounds.size
    let scale: CGFloat = 2.0

    // Host temporarily in a strictly unordered, invisible offscreen NSWindow so AppKit
    // materializes NSControl / NSTableView / NSCollectionView backing layers AND Core Animation
    // computes full CALayer.transform / CATransform3D geometry (never calls orderFront!).
    let offscreenWindow = NSWindow(
        contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    offscreenWindow.isReleasedWhenClosed = false
    offscreenWindow.ignoresMouseEvents = true
    offscreenWindow.isOpaque = false
    offscreenWindow.backgroundColor = .clear
    offscreenWindow.appearance = appearance
    offscreenWindow.contentView = canvas
    defer {
        offscreenWindow.contentView = nil
        offscreenWindow.close()
    }

    var ambiguousDescription: String?
    appearance.performAsCurrentDrawingAppearance {
        prepareLayersForOffscreenComposite(in: canvas, scale: scale)
        propagateEffectiveAppearance(in: canvas)
        canvas.layoutSubtreeIfNeeded()
        ambiguousDescription = findAmbiguousLayoutView(in: canvas)
    }

    if let ambiguousDescription {
        throw NSError(
            domain: "QuickShelfVisualQA",
            code: 201,
            userInfo: [NSLocalizedDescriptionKey: "Ambiguous layout in \(sceneName): \(ambiguousDescription)"]
        )
    }

    let pixelW = max(1, Int(size.width.rounded()) * Int(scale))
    let pixelH = max(1, Int(size.height.rounded()) * Int(scale))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelW,
        pixelsHigh: pixelH,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "QuickShelfVisualQA", code: 202, userInfo: [NSLocalizedDescriptionKey: "Failed to create @2x bitmap rep"])
    }
    rep.size = size

    appearance.performAsCurrentDrawingAppearance {
        // Trigger AppKit view display pass so NSControl / NSTableView backing layers are populated
        canvas.needsDisplay = true
        offscreenWindow.displayIfNeeded()
        canvas.displayIfNeeded()
        if let rootLayer = canvas.layer {
            setLayerContentsScaleRecursively(rootLayer, scale: scale)
        }
        CATransaction.flush()

        // Composite full Core Animation layer tree (honors CALayer.transform, CATransform3D, CAShapeLayer, shadows)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx
        let cgCtx = nsCtx.cgContext
        cgCtx.interpolationQuality = .high
        cgCtx.scaleBy(x: scale, y: scale)
        if let rootLayer = canvas.layer {
            rootLayer.render(in: cgCtx)
        } else {
            canvas.cacheDisplay(in: canvas.bounds, to: rep)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "QuickShelfVisualQA", code: 203, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG for \(sceneName)"])
    }
    try pngData.write(to: outputURL, options: .atomic)
}

@MainActor
private func buildCompactShelfPreview(
    color: ShelfColor,
    items: [ShelfItem],
    customTitle: String? = nil,
    isPinned: Bool = false,
    isDropTargeted: Bool = false,
    isOptionKeyHeld: Bool = false,
    forceReduceTransparency: Bool? = nil
) -> ShelfSurfaceView {
    let size = ShelfAppearance.compactSize
    let surface = ShelfSurfaceView(cornerRadius: ShelfAppearance.compactCornerRadius, shelfColor: color)
    surface.frame = NSRect(origin: .zero, size: size)
    surface.offscreenPreviewMode = true
    surface.forceReduceTransparency = forceReduceTransparency
    surface.isDropTargeted = isDropTargeted

    let header = ShelfCompactHeaderView()
    header.shelfColor = color
    header.isPinned = isPinned
    header.isKeyWindowActive = true
    header.isEmpty = items.isEmpty
    header.isOptionKeyHeld = isOptionKeyHeld
    header.updateVisualState()

    let stack = ShelfCompactStackView()
    stack.shelfColor = color
    stack.isDropTargeted = isDropTargeted
    stack.translatesAutoresizingMaskIntoConstraints = false
    stack.update(items: items, animateDropIn: false)

    let titleBtn = ShelfCompactTitleButton()
    titleBtn.titleText = customTitle ?? (items.isEmpty ? "Empty Shelf" : ShelfItem.smartSummaryTitle(for: items))
    titleBtn.tooltipText = titleBtn.titleText
    titleBtn.showsExpandChevron = !items.isEmpty
    titleBtn.isExpanded = false

    let container = surface.contentContainer
    container.addSubview(header)
    container.addSubview(stack)
    container.addSubview(titleBtn)

    NSLayoutConstraint.activate([
        header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        header.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
        header.heightAnchor.constraint(equalToConstant: 32),

        stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
        stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
        stack.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
        stack.bottomAnchor.constraint(equalTo: titleBtn.topAnchor, constant: -4),

        titleBtn.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        titleBtn.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
        titleBtn.widthAnchor.constraint(equalToConstant: 172),
        titleBtn.heightAnchor.constraint(equalToConstant: 26)
    ])

    surface.layoutSubtreeIfNeeded()
    return surface
}

@MainActor
private func buildExpandedDetailPreview(
    items: [ShelfItem],
    layoutMode: DetailLayoutMode,
    color: ShelfColor = .blue
) -> ShelfSurfaceView {
    let detailView = ShelfDetailView(shelfID: UUID(), layoutMode: layoutMode)
    detailView.shelfColor = color
    detailView.showItemMetadata = true
    detailView.translatesAutoresizingMaskIntoConstraints = false
    detailView.reload(items: items)
    if layoutMode == .list {
        detailView.focusSearchField()
    }

    let size = detailView.preferredContentSize(for: items.count)
    let surface = ShelfSurfaceView(cornerRadius: ShelfAppearance.detailCornerRadius, shelfColor: color)
    surface.frame = NSRect(origin: .zero, size: size)
    surface.offscreenPreviewMode = true

    let header = ShelfCompactHeaderView()
    header.shelfColor = color
    header.isPinned = true
    header.isKeyWindowActive = true
    header.isEmpty = items.isEmpty
    header.updateVisualState()

    let titleBtn = ShelfCompactTitleButton()
    titleBtn.titleText = ShelfItem.smartSummaryTitle(for: items)
    titleBtn.isExpanded = true

    let container = surface.contentContainer
    container.addSubview(header)
    container.addSubview(detailView)
    container.addSubview(titleBtn)

    NSLayoutConstraint.activate([
        header.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        header.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        header.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
        header.heightAnchor.constraint(equalToConstant: 32),

        detailView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
        detailView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        detailView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 2),
        detailView.bottomAnchor.constraint(equalTo: titleBtn.topAnchor, constant: -4),

        titleBtn.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        titleBtn.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        titleBtn.widthAnchor.constraint(equalToConstant: min(260, size.width - 28)),
        titleBtn.heightAnchor.constraint(equalToConstant: 26)
    ])

    surface.layoutSubtreeIfNeeded()
    // Select first two items AFTER layout so List Mode keeps row 0 (Sunset_Coast.png) scrolled at the very top
    _ = detailView.navigateSelection(keyCode: 124, extendSelection: false)
    _ = detailView.navigateSelection(keyCode: 124, extendSelection: true)
    scrollAllScrollViewsToTop(in: detailView)
    surface.layoutSubtreeIfNeeded()
    return surface
}

@MainActor
private func scrollAllScrollViewsToTop(in view: NSView) {
    if let scrollView = view as? NSScrollView {
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
    for sub in view.subviews {
        scrollAllScrollViewsToTop(in: sub)
    }
}

@MainActor
private func makeWindowChromeCard(title: String, contentView: NSView, isDark: Bool) -> NSView {
    let headerHeight: CGFloat = 32
    let size = NSSize(width: contentView.frame.width, height: contentView.frame.height + headerHeight)
    let card = NSView(frame: NSRect(origin: .zero, size: size))
    card.wantsLayer = true
    card.layer?.cornerRadius = 12
    card.layer?.cornerCurve = .continuous
    card.layer?.masksToBounds = true
    card.layer?.backgroundColor = (isDark
        ? NSColor(srgbRed: 0.15, green: 0.15, blue: 0.17, alpha: 1.0)
        : NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1.0)).cgColor
    card.layer?.borderWidth = 1
    card.layer?.borderColor = (isDark
        ? NSColor.white.withAlphaComponent(0.14)
        : NSColor.black.withAlphaComponent(0.12)).cgColor

    let titleBar = NSView(frame: NSRect(x: 0, y: size.height - headerHeight, width: size.width, height: headerHeight))
    titleBar.wantsLayer = true
    titleBar.layer?.backgroundColor = (isDark
        ? NSColor.white.withAlphaComponent(0.05)
        : NSColor.black.withAlphaComponent(0.035)).cgColor

    let dots: [NSColor] = [.systemRed, .systemYellow, .systemGreen]
    for (idx, dotColor) in dots.enumerated() {
        let dot = NSView(frame: NSRect(x: 14 + CGFloat(idx) * 18, y: 10, width: 11, height: 11))
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5.5
        dot.layer?.backgroundColor = dotColor.withAlphaComponent(0.88).cgColor
        titleBar.addSubview(dot)
    }

    let titleLabel = NSTextField(labelWithString: title)
    titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    titleLabel.textColor = isDark ? .white : .labelColor
    titleLabel.alignment = .center
    titleLabel.frame = NSRect(x: 80, y: 7, width: size.width - 160, height: 18)
    titleBar.addSubview(titleLabel)

    contentView.removeFromSuperview()
    contentView.translatesAutoresizingMaskIntoConstraints = true
    contentView.frame = NSRect(x: 0, y: 0, width: size.width, height: size.height - headerHeight)
    card.addSubview(contentView)
    card.addSubview(titleBar)
    return card
}

@MainActor
private func buildMenuBarPreviewCard(isDark: Bool) -> NSView {
    let width: CGFloat = 276
    let height: CGFloat = 256
    let surface = ShelfSurfaceView(cornerRadius: 12, shelfColor: .neutral)
    surface.frame = NSRect(x: 0, y: 0, width: width, height: height)
    surface.offscreenPreviewMode = true

    let rows: [(title: String, trailing: String?, dotColor: ShelfColor?, isHeader: Bool, isSeparator: Bool)] = [
        ("New Empty Shelf", "⌃⌥Space", nil, false, false),
        ("New Shelf from Clipboard", "⌃⌥V", nil, false, false),
        ("", nil, nil, false, true),
        ("PINNED SHELVES", nil, nil, true, false),
        ("Design Assets (4)", "▸", .purple, false, false),
        ("Q4 Receipts (2)", "▸", .green, false, false),
        ("", nil, nil, false, true),
        ("Recent Shelves (5)", "▸", .blue, false, false),
        ("Close All Shelves", nil, nil, false, false),
        ("", nil, nil, false, true),
        ("Settings…", "⌘,", nil, false, false),
        ("Quit QuickShelf", "⌘Q", nil, false, false)
    ]

    let stack = NSStackView()
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    surface.contentContainer.addSubview(stack)
    NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: surface.contentContainer.leadingAnchor, constant: 12),
        stack.trailingAnchor.constraint(equalTo: surface.contentContainer.trailingAnchor, constant: -12),
        stack.topAnchor.constraint(equalTo: surface.contentContainer.topAnchor, constant: 12),
        stack.bottomAnchor.constraint(lessThanOrEqualTo: surface.contentContainer.bottomAnchor, constant: -10)
    ])

    for row in rows {
        if row.isSeparator {
            let sep = NSView()
            sep.translatesAutoresizingMaskIntoConstraints = false
            sep.wantsLayer = true
            sep.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
            sep.heightAnchor.constraint(equalToConstant: 1).isActive = true
            stack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            continue
        }
        if row.isHeader {
            let hdr = NSTextField(labelWithString: row.title)
            hdr.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            hdr.textColor = .tertiaryLabelColor
            hdr.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(hdr)
            continue
        }

        let rowView = NSView()
        rowView.translatesAutoresizingMaskIntoConstraints = false
        rowView.heightAnchor.constraint(equalToConstant: 21).isActive = true

        let leadingStack = NSStackView()
        leadingStack.orientation = .horizontal
        leadingStack.alignment = .centerY
        leadingStack.spacing = 7
        leadingStack.translatesAutoresizingMaskIntoConstraints = false

        if let dotColor = row.dotColor {
            let dot = NSView()
            dot.translatesAutoresizingMaskIntoConstraints = false
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 4.5
            dot.layer?.backgroundColor = ShelfColorPalette.swatchColor(for: dotColor).cgColor
            dot.widthAnchor.constraint(equalToConstant: 9).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 9).isActive = true
            leadingStack.addArrangedSubview(dot)
        }

        let lbl = NSTextField(labelWithString: row.title)
        lbl.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        lbl.textColor = isDark ? .white : .labelColor
        lbl.translatesAutoresizingMaskIntoConstraints = false
        leadingStack.addArrangedSubview(lbl)
        rowView.addSubview(leadingStack)

        NSLayoutConstraint.activate([
            leadingStack.leadingAnchor.constraint(equalTo: rowView.leadingAnchor, constant: 4),
            leadingStack.centerYAnchor.constraint(equalTo: rowView.centerYAnchor)
        ])

        if let trailing = row.trailing {
            let tr = NSTextField(labelWithString: trailing)
            tr.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            tr.textColor = .secondaryLabelColor
            tr.translatesAutoresizingMaskIntoConstraints = false
            rowView.addSubview(tr)
            NSLayoutConstraint.activate([
                tr.trailingAnchor.constraint(equalTo: rowView.trailingAnchor, constant: -4),
                tr.centerYAnchor.constraint(equalTo: rowView.centerYAnchor),
                tr.leadingAnchor.constraint(greaterThanOrEqualTo: leadingStack.trailingAnchor, constant: 8)
            ])
        }

        stack.addArrangedSubview(rowView)
        rowView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    surface.layoutSubtreeIfNeeded()
    return surface
}

@MainActor
private func runVisualQARenderer(outputDirectory: String) -> Int32 {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    let fm = FileManager.default
    let outURL = URL(fileURLWithPath: outputDirectory, isDirectory: true)
    let fixtureDir = fm.temporaryDirectory.appendingPathComponent("quickshelf-visual-qa-\(UUID().uuidString)", isDirectory: true)
    let suiteName = "com.quickshelf.visual-qa.\(UUID().uuidString)"
    let qaDefaults = UserDefaults(suiteName: suiteName)!

    do {
        try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: fixtureDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: fixtureDir)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        // Build rich realistic fixture files
        let photo1URL = fixtureDir.appendingPathComponent("Sunset_Coast.png")
        try makeSyntheticPhotoPNGData(width: 640, height: 420, variant: 0).write(to: photo1URL)

        let photo2URL = fixtureDir.appendingPathComponent("UI_Design_Card.png")
        try makeSyntheticPhotoPNGData(width: 480, height: 360, variant: 1).write(to: photo2URL)

        let pdfURL = fixtureDir.appendingPathComponent("Q4_Product_Report.pdf")
        try makeSyntheticMultiPagePDF(at: pdfURL, pageCount: 4)

        let vnTextURL = fixtureDir.appendingPathComponent("Tài liệu dự án.txt")
        try Data("Danh sách phát hành QuickShelf v2:\n- Desktop Stacks 3-card fan\n- Inline Detail View Grid & List\n- Offline Quick Actions".utf8).write(to: vnTextURL)

        let folderURL = fixtureDir.appendingPathComponent("Design Assets", isDirectory: true)
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let itemPhoto1 = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: photo1URL)))
        let itemPhoto2 = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: photo2URL)))
        let itemPDF = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: pdfURL)))
        let itemText = ShelfItem(payload: .text(TextPayload(plainText: "QuickShelf Q4 launch notes\n• Offline ZIP & Merge PDF\n• Notch Drop Pill\n• 8 Color Tints")))
        let itemURL = ShelfItem(payload: .url(URLPayload(url: URL(string: "https://developer.apple.com/design/human-interface-guidelines/")!, title: "Apple HIG")))
        let itemFolder = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: folderURL)))
        let itemVNText = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: vnTextURL)))

        let fiveItems = [itemPhoto1, itemPDF, itemPhoto2, itemText, itemURL]
        let detailItems = [itemPhoto1, itemPDF, itemPhoto2, itemVNText, itemFolder, itemURL]

        // Shared Settings + History stores for Settings scenes
        let settingsStore = ShelfSettingsStore(userDefaults: qaDefaults)
        settingsStore.update {
            $0.defaultShelfColor = .blue
            $0.shakeSensitivity = .medium
        }
        let historyStore = ShelfHistoryStore(storageURL: nil, maxRecentCount: 10)
        historyStore.recordClosedShelf(
            ShelfSnapshot(
                title: "Q4 Pitch Deck",
                color: .blue,
                isPinned: false,
                items: [ShelfItemSnapshot(item: itemPDF, includeBookmarks: false)]
            )
        )
        let hotkeyManager = GlobalHotkeyManager(isHeadless: true)
        let settingsController = SettingsWindowController(
            settingsStore: settingsStore,
            historyStore: historyStore,
            hotkeyManager: hotkeyManager,
            isHeadless: true
        )
        defer { settingsController.close() }

        let modes: [(suffix: String, appearance: NSAppearance, isDark: Bool)] = [
            ("light", NSAppearance(named: .aqua)!, false),
            ("dark", NSAppearance(named: .darkAqua)!, true)
        ]

        var renderedCount = 0

        for mode in modes {
            // 1. Compact empty shelf
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 276, height: 276), isDark: mode.isDark)
                let shelf = buildCompactShelfPreview(color: .neutral, items: [])
                shelf.frame.origin = NSPoint(x: 40, y: 40)
                canvas.shadowFrames = [(shelf.frame, ShelfAppearance.compactCornerRadius)]
                canvas.addSubview(shelf)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "01_compact_empty_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("01_compact_empty_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 2. Compact 1-item & 5-item (3-card Desktop Stacks)
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 500, height: 276), isDark: mode.isDark)
                let oneItemShelf = buildCompactShelfPreview(color: .neutral, items: [itemPhoto1])
                oneItemShelf.frame.origin = NSPoint(x: 36, y: 40)
                let fiveItemShelf = buildCompactShelfPreview(color: .neutral, items: fiveItems, isPinned: true)
                fiveItemShelf.frame.origin = NSPoint(x: 268, y: 40)
                canvas.shadowFrames = [
                    (oneItemShelf.frame, ShelfAppearance.compactCornerRadius),
                    (fiveItemShelf.frame, ShelfAppearance.compactCornerRadius)
                ]
                canvas.addSubview(oneItemShelf)
                canvas.addSubview(fiveItemShelf)
                drainRunLoop(for: 0.12)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "02_compact_stack_populated_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("02_compact_stack_populated_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 3. 2x4 Contact Sheet of all 8 ShelfColors
            do {
                let cols = 4
                let cellW: CGFloat = 196
                let cellH: CGFloat = 196
                let gap: CGFloat = 22
                let pad: CGFloat = 28
                let totalW = pad * 2 + CGFloat(cols) * cellW + CGFloat(cols - 1) * gap
                let totalH = pad * 2 + 2 * cellH + gap
                let canvas = VisualQABackdropCanvas(size: NSSize(width: totalW, height: totalH), isDark: mode.isDark)

                for (idx, color) in ShelfColor.allCases.enumerated() {
                    let row = idx / cols
                    let col = idx % cols
                    let x = pad + CGFloat(col) * (cellW + gap)
                    let y = totalH - pad - cellH - CGFloat(row) * (cellH + gap)
                    let shelf = buildCompactShelfPreview(
                        color: color,
                        items: fiveItems,
                        customTitle: color.displayName,
                        isPinned: (color == .blue || color == .purple)
                    )
                    shelf.frame.origin = NSPoint(x: x, y: y)
                    canvas.shadowFrames.append((shelf.frame, ShelfAppearance.compactCornerRadius))
                    canvas.addSubview(shelf)
                }
                drainRunLoop(for: 0.12)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "03_compact_colors_grid_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("03_compact_colors_grid_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 4. Reduce Transparency (opaque high-contrast fallback)
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 688, height: 264), isDark: mode.isDark)
                let colors: [ShelfColor] = [.neutral, .blue, .yellow]
                for (idx, color) in colors.enumerated() {
                    let shelf = buildCompactShelfPreview(
                        color: color,
                        items: fiveItems,
                        customTitle: "\(color.displayName) Opaque",
                        forceReduceTransparency: true
                    )
                    shelf.frame.origin = NSPoint(x: 28 + CGFloat(idx) * 218, y: 34)
                    canvas.shadowFrames.append((shelf.frame, ShelfAppearance.compactCornerRadius))
                    canvas.addSubview(shelf)
                }
                drainRunLoop(for: 0.10)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "04_compact_reduce_transparency_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("04_compact_reduce_transparency_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 5. Detail View — Grid Mode
            do {
                let detailShelf = buildExpandedDetailPreview(items: detailItems, layoutMode: .grid, color: .blue)
                let pad: CGFloat = 34
                let canvas = VisualQABackdropCanvas(
                    size: NSSize(width: detailShelf.frame.width + pad * 2, height: detailShelf.frame.height + pad * 2),
                    isDark: mode.isDark
                )
                detailShelf.frame.origin = NSPoint(x: pad, y: pad)
                canvas.shadowFrames = [(detailShelf.frame, ShelfAppearance.detailCornerRadius)]
                canvas.addSubview(detailShelf)
                drainRunLoop(for: 0.14)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "05_detail_grid_mode_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("05_detail_grid_mode_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 6. Detail View — List Mode
            do {
                let detailShelf = buildExpandedDetailPreview(items: detailItems, layoutMode: .list, color: .purple)
                let pad: CGFloat = 34
                let canvas = VisualQABackdropCanvas(
                    size: NSSize(width: detailShelf.frame.width + pad * 2, height: detailShelf.frame.height + pad * 2),
                    isDark: mode.isDark
                )
                detailShelf.frame.origin = NSPoint(x: pad, y: pad)
                canvas.shadowFrames = [(detailShelf.frame, ShelfAppearance.detailCornerRadius)]
                canvas.addSubview(detailShelf)
                drainRunLoop(for: 0.14)
                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "06_detail_list_mode_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("06_detail_list_mode_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 7. Docked Edge Tabs (Left & Right) + Hover Tooltip Pills
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 520, height: 220), isDark: mode.isDark)
                let dockLeft = ShelfDockController()
                dockLeft.isHeadlessOverride = true
                let storeLeft = ShelfStore(spawnReason: .manual, color: .blue, customName: "Design Kit")
                _ = storeLeft.append(payloads: fiveItems.map(\.payload))
                let leftTab = dockLeft.makeDockedTabView(store: storeLeft, edge: .left)
                leftTab.translatesAutoresizingMaskIntoConstraints = true
                leftTab.frame = NSRect(x: 0, y: 54, width: ShelfAppearance.dockedTabSize.width, height: ShelfAppearance.dockedTabSize.height)

                let leftTooltip = dockLeft.makeTooltipPillView(title: "Design Kit", subtitle: "5 items · 4.2 MB", shelfColor: .blue)
                leftTooltip.translatesAutoresizingMaskIntoConstraints = true
                leftTooltip.layoutSubtreeIfNeeded()
                let leftTipW = min(max(leftTooltip.fittingSize.width, 132), 204)
                leftTooltip.frame = NSRect(x: leftTab.frame.maxX + 8, y: leftTab.frame.midY - 15, width: leftTipW, height: 30)

                let dockRight = ShelfDockController()
                dockRight.isHeadlessOverride = true
                let storeRight = ShelfStore(spawnReason: .manual, color: .orange, customName: "Exports")
                _ = storeRight.append(payloads: [itemPDF.payload, itemPhoto1.payload])
                let rightTab = dockRight.makeDockedTabView(store: storeRight, edge: .right)
                rightTab.translatesAutoresizingMaskIntoConstraints = true
                rightTab.frame = NSRect(
                    x: canvas.bounds.width - ShelfAppearance.dockedTabSize.width,
                    y: 54,
                    width: ShelfAppearance.dockedTabSize.width,
                    height: ShelfAppearance.dockedTabSize.height
                )

                let rightTooltip = dockRight.makeTooltipPillView(title: "Exports", subtitle: "2 items", shelfColor: .orange)
                rightTooltip.translatesAutoresizingMaskIntoConstraints = true
                rightTooltip.layoutSubtreeIfNeeded()
                let rightTipW = min(max(rightTooltip.fittingSize.width, 118), 204)
                rightTooltip.frame = NSRect(x: rightTab.frame.minX - 8 - rightTipW, y: rightTab.frame.midY - 15, width: rightTipW, height: 30)

                canvas.shadowFrames = [
                    (leftTab.frame, 12),
                    (leftTooltip.frame, 10),
                    (rightTab.frame, 12),
                    (rightTooltip.frame, 10)
                ]
                canvas.addSubview(leftTab)
                canvas.addSubview(leftTooltip)
                canvas.addSubview(rightTab)
                canvas.addSubview(rightTooltip)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "07_docked_tab_and_tooltip_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("07_docked_tab_and_tooltip_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 8. Completion Toast Banner + Command Bar Popover
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 420, height: 396), isDark: mode.isDark)
                let toast = ShelfToastBanner(frame: NSRect(x: 42, y: 332, width: 336, height: ShelfAppearance.toastHeight))
                toast.translatesAutoresizingMaskIntoConstraints = true
                toast.show(
                    message: "Compressed 3 images · Saved 58%",
                    symbolName: "checkmark.circle.fill",
                    actionTitle: "Reveal",
                    duration: 3.5
                )
                toast.offscreenPreviewMode = true

                let commandBar = CommandBarPopover()
                commandBar.isHeadlessOverride = true
                commandBar.surfaceView.offscreenPreviewMode = true
                commandBar.updateEntries([
                    CommandBarEntry(id: "zip", title: "Compress to ZIP", subtitle: "Archive 5 items", symbolName: "doc.zipper", shortcutHint: nil, category: .quickAction),
                    CommandBarEntry(id: "pdf", title: "Merge into PDF", subtitle: "Combine PDFs & Images", symbolName: "doc.richtext", shortcutHint: nil, category: .quickAction),
                    CommandBarEntry(id: "ocr", title: "Extract Text (OCR)", subtitle: "Vision · EN & VI", symbolName: "text.viewfinder", shortcutHint: nil, category: .quickAction),
                    CommandBarEntry(id: "dock", title: "Dock to Left Edge", subtitle: "Collapse to edge tab", symbolName: "sidebar.left", shortcutHint: "⇧D", category: .shelf),
                    CommandBarEntry(id: "color-blue", title: "Color: Blue", subtitle: nil, symbolName: "circle.fill", shortcutHint: nil, category: .color, swatchColor: .blue),
                    CommandBarEntry(id: "color-purple", title: "Color: Purple", subtitle: nil, symbolName: "circle.fill", shortcutHint: nil, category: .color, swatchColor: .purple)
                ])
                let barView = commandBar.contentView
                barView.translatesAutoresizingMaskIntoConstraints = true
                barView.frame = NSRect(x: 62, y: 34, width: CommandBarPopover.preferredWidth, height: 274)

                canvas.shadowFrames = [(toast.frame, 12), (barView.frame, 14)]
                canvas.addSubview(toast)
                canvas.addSubview(barView)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "08_toast_and_command_bar_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("08_toast_and_command_bar_\(mode.suffix).png")
                )
                commandBar.teardown()
                renderedCount += 1
            }

            // 9. Settings — General & Triggers Tabs
            do {
                let generalView = settingsController.contentViewForTab(.general)
                let triggersView = settingsController.contentViewForTab(.triggers)
                let card1 = makeWindowChromeCard(title: "Settings — General", contentView: generalView, isDark: mode.isDark)
                let card2 = makeWindowChromeCard(title: "Settings — Triggers", contentView: triggersView, isDark: mode.isDark)

                let pad: CGFloat = 28
                let gap: CGFloat = 24
                let canvasW = pad * 2 + card1.frame.width + gap + card2.frame.width
                let canvasH = pad * 2 + max(card1.frame.height, card2.frame.height)
                let canvas = VisualQABackdropCanvas(size: NSSize(width: canvasW, height: canvasH), isDark: mode.isDark)
                card1.frame.origin = NSPoint(x: pad, y: canvasH - pad - card1.frame.height)
                card2.frame.origin = NSPoint(x: pad + card1.frame.width + gap, y: canvasH - pad - card2.frame.height)
                canvas.shadowFrames = [(card1.frame, 12), (card2.frame, 12)]
                canvas.addSubview(card1)
                canvas.addSubview(card2)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "09_settings_general_triggers_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("09_settings_general_triggers_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 10. Settings — Appearance, Ignored Apps & Shortcuts Tabs
            do {
                let appView = settingsController.contentViewForTab(.appearance)
                let ignoredView = settingsController.contentViewForTab(.ignoredApps)
                let shortcutsView = settingsController.contentViewForTab(.shortcuts)

                let card1 = makeWindowChromeCard(title: "Settings — Appearance", contentView: appView, isDark: mode.isDark)
                let card2 = makeWindowChromeCard(title: "Settings — Ignored Apps", contentView: ignoredView, isDark: mode.isDark)
                let card3 = makeWindowChromeCard(title: "Settings — Shortcuts", contentView: shortcutsView, isDark: mode.isDark)

                let pad: CGFloat = 24
                let gap: CGFloat = 20
                let canvasW = pad * 2 + card1.frame.width + card2.frame.width + card3.frame.width + gap * 2
                let canvasH = pad * 2 + max(card1.frame.height, max(card2.frame.height, card3.frame.height))
                let canvas = VisualQABackdropCanvas(size: NSSize(width: canvasW, height: canvasH), isDark: mode.isDark)

                card1.frame.origin = NSPoint(x: pad, y: canvasH - pad - card1.frame.height)
                card2.frame.origin = NSPoint(x: card1.frame.maxX + gap, y: canvasH - pad - card2.frame.height)
                card3.frame.origin = NSPoint(x: card2.frame.maxX + gap, y: canvasH - pad - card3.frame.height)
                canvas.shadowFrames = [(card1.frame, 12), (card2.frame, 12), (card3.frame, 12)]
                canvas.addSubview(card1)
                canvas.addSubview(card2)
                canvas.addSubview(card3)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "10_settings_appearance_ignored_shortcuts_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("10_settings_appearance_ignored_shortcuts_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 11. Dedicated Close-Up: Drag-Hover Glow & Option-Hover Clear Morph
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 500, height: 276), isDark: mode.isDark)
                let glowShelf = buildCompactShelfPreview(
                    color: .blue,
                    items: [],
                    isDropTargeted: true
                )
                glowShelf.frame.origin = NSPoint(x: 36, y: 40)

                let optionMorphShelf = buildCompactShelfPreview(
                    color: .orange,
                    items: fiveItems,
                    isPinned: false,
                    isOptionKeyHeld: true
                )
                optionMorphShelf.frame.origin = NSPoint(x: 268, y: 40)

                canvas.shadowFrames = [
                    (glowShelf.frame, ShelfAppearance.compactCornerRadius),
                    (optionMorphShelf.frame, ShelfAppearance.compactCornerRadius)
                ]
                canvas.addSubview(glowShelf)
                canvas.addSubview(optionMorphShelf)
                drainRunLoop(for: 0.10)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "11_compact_hover_and_option_morph_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("11_compact_hover_and_option_morph_\(mode.suffix).png")
                )
                renderedCount += 1
            }

            // 12. Dedicated Close-Up: MacBook Notch Expanded Drop Pill & Menu Bar Preview
            do {
                let canvas = VisualQABackdropCanvas(size: NSSize(width: 460, height: 380), isDark: mode.isDark)

                // Simulated macOS top menu bar strip
                let menuBarStrip = NSView(frame: NSRect(x: 0, y: 348, width: 460, height: 32))
                menuBarStrip.wantsLayer = true
                menuBarStrip.layer?.backgroundColor = (mode.isDark
                    ? NSColor.black.withAlphaComponent(0.55)
                    : NSColor.white.withAlphaComponent(0.60)).cgColor
                canvas.addSubview(menuBarStrip)

                let notchPill = NotchDropController.makePreviewPillView(width: 256, height: 74, isHovered: true)
                notchPill.translatesAutoresizingMaskIntoConstraints = true
                notchPill.frame = NSRect(x: (460 - 256) * 0.5, y: 380 - 74, width: 256, height: 74)
                canvas.addSubview(notchPill)

                let menuPreview = buildMenuBarPreviewCard(isDark: mode.isDark)
                menuPreview.frame.origin = NSPoint(x: (460 - menuPreview.frame.width) * 0.5, y: 26)
                canvas.shadowFrames = [(menuPreview.frame, 12)]
                canvas.addSubview(menuPreview)

                try renderCanvasToPNG(
                    canvas: canvas,
                    appearance: mode.appearance,
                    sceneName: "12_notch_and_menubar_preview_\(mode.suffix)",
                    outputURL: outURL.appendingPathComponent("12_notch_and_menubar_preview_\(mode.suffix).png")
                )
                renderedCount += 1
            }
        }

        print("VISUAL_QA_OK count=\(renderedCount) ambiguous_layouts=0 outdir=\(outURL.path)")
        return 0
    } catch {
        fputs("VISUAL_QA_FAILED: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

// MARK: - Entry Point

MainActor.assumeIsolated {
    let args = CommandLine.arguments
    if args.contains("--e2e-lifecycle-probe") {
        let code = runE2ELifecycleProbe()
        exit(code)
    }

    if let idx = args.firstIndex(of: "--render-visual-qa") {
        let outDir: String
        if idx + 1 < args.count {
            outDir = args[idx + 1]
        } else {
            outDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("quickshelf-visual-qa", isDirectory: true).path
        }
        let code = runVisualQARenderer(outputDirectory: outDir)
        exit(code)
    }

    let headlessIdle = args.contains("--headless-idle-probe")
    let app = NSApplication.shared
    app.setActivationPolicy(headlessIdle ? .prohibited : .accessory)
    let delegate = AppLifecycleDelegate(headlessIdle: headlessIdle)
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
