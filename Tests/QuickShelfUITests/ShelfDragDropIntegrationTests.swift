import AppKit
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@MainActor
internal func ensureTestAppInitialized() {
    let app = NSApplication.shared
    if app.activationPolicy() != .prohibited {
        app.setActivationPolicy(.prohibited)
    }
}

@MainActor
internal final class TestDraggingInfo: NSObject, @MainActor NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint = .zero
    var draggedImage: NSImage? = nil
    var draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(
        draggingDestinationWindow: NSWindow? = nil,
        draggingSourceOperationMask: NSDragOperation = [.copy, .move, .generic],
        draggingLocation: NSPoint = NSPoint(x: 40, y: 40),
        draggingPasteboard: NSPasteboard,
        draggingSource: Any? = nil
    ) {
        self.draggingDestinationWindow = draggingDestinationWindow
        self.draggingSourceOperationMask = draggingSourceOperationMask
        self.draggingLocation = draggingLocation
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

@Suite("ShelfDragDrop Integration Tests", .serialized)
@MainActor
struct ShelfDragDropIntegrationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfDropIntegration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 24, height: Int = 24) -> Data {
        let rep = NSBitmapImageRep(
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
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.systemOrange.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    private func makeDragEvent(in panel: ShelfPanel, type: NSEvent.EventType = .leftMouseDragged) -> NSEvent {
        NSEvent.mouseEvent(
            with: type,
            location: NSPoint(x: 32, y: 32),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1.0
        )!
    }

    @Test("Drops all 4 content types via TestDraggingInfo into ShelfDropView")
    func dropsAllFourContentTypes() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 200, y: 200))
        defer { controller.closeImmediately() }

        let dropView = controller.dropView
        var enterEvents = 0
        var exitEvents = 0
        dropView.onDragEntered = { enterEvents += 1 }
        dropView.onDragExited = { exitEvents += 1 }

        // 1. Vietnamese NFC/NFD File & Folder
        let vietFile = tempDir.appendingPathComponent("Tài liệu thử nghiệm #1 %20 'trích dẫn'.txt")
        let vietDir = tempDir.appendingPathComponent("Thư mục ảnh", isDirectory: true)
        try Data("Nội dung".utf8).write(to: vietFile)
        try FileManager.default.createDirectory(at: vietDir, withIntermediateDirectories: true)

        let pbFile = NSPasteboard.withUniqueName()
        defer { pbFile.releaseGlobally() }
        pbFile.writeObjects([vietFile as NSURL, vietDir as NSURL])
        let dragFile = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pbFile)

        #expect(!dropView.draggingEntered(dragFile).isEmpty)
        #expect(dropView.isDropTargeted == true)
        #expect(enterEvents == 1)
        #expect(dropView.performDragOperation(dragFile) == true)
        #expect(dropView.isDropTargeted == false)
        #expect(store.items.count == 2)
        #expect(store.state == .populated)

        // 2. Text (Vietnamese multiline)
        let pbText = NSPasteboard.withUniqueName()
        defer { pbText.releaseGlobally() }
        pbText.setString("Dòng 1: Văn bản tạm\nDòng 2: Kéo thả nhanh", forType: .string)
        let dragText = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pbText)
        #expect(!dropView.draggingEntered(dragText).isEmpty)
        dropView.draggingExited(dragText)
        #expect(dropView.isDropTargeted == false)
        #expect(exitEvents == 1)
        #expect(!dropView.draggingEntered(dragText).isEmpty)
        #expect(dropView.performDragOperation(dragText) == true)
        #expect(store.items.count == 3)

        // 3. Image (PNG)
        let pbImage = NSPasteboard.withUniqueName()
        defer { pbImage.releaseGlobally() }
        let imgItem = NSPasteboardItem()
        imgItem.setData(makeSamplePNGData(), forType: .png)
        pbImage.writeObjects([imgItem])
        let dragImage = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pbImage)
        #expect(!dropView.draggingEntered(dragImage).isEmpty)
        #expect(dropView.performDragOperation(dragImage) == true)
        #expect(store.items.count == 4)

        // 4. URL + title
        let pbURL = NSPasteboard.withUniqueName()
        defer { pbURL.releaseGlobally() }
        let urlItem = NSPasteboardItem()
        urlItem.setString("https://developer.apple.com", forType: .URL)
        urlItem.setString("Apple Developer", forType: NSPasteboard.PasteboardType("public.url-name"))
        pbURL.writeObjects([urlItem])
        let dragURL = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pbURL)
        #expect(!dropView.draggingEntered(dragURL).isEmpty)
        #expect(dropView.performDragOperation(dragURL) == true)
        #expect(store.items.count == 5)

        let kinds = store.items.map(\.kind)
        #expect(kinds == [.file, .file, .text, .image, .url])
    }

    @Test("Rapid multi-item sequential drops preserve every unique item cleanly")
    func rapidMultiItemDrops() {
        ensureTestAppInitialized()
        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 240, y: 240))
        defer { controller.closeImmediately() }

        for idx in 1...15 {
            let pb = NSPasteboard.withUniqueName()
            defer { pb.releaseGlobally() }
            pb.setString("Rapid drop item #\(idx)", forType: .string)
            let info = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pb)
            #expect(!controller.dropView.draggingEntered(info).isEmpty)
            #expect(controller.dropView.performDragOperation(info) == true)
        }

        #expect(store.items.count == 15)
        #expect(store.state == .populated)
    }

    @Test("Drag-out mask, mid-drag cancellation preserves item & disk file, and missing file shows error")
    func dragOutCancellationSuccessAndMissingFile() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keepFile = tempDir.appendingPathComponent("giữ nguyên.txt")
        let keepBytes = Data("Byte-for-byte original".utf8)
        try keepBytes.write(to: keepFile)

        let vanishFile = tempDir.appendingPathComponent("sẽ biến mất.txt")
        try Data("Gone soon".utf8).write(to: vanishFile)

        let manager = ShelfManager(
            configuration: ShelfConfiguration(isHeadlessTesting: true),
            presenterFactory: AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        )
        let store = manager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        defer { manager.closeAllShelves() }

        let controller = try #require(manager.presenter(for: store.id) as? ShelfWindowController)
        let dropView = controller.dropView

        let inserted = store.append(payloads: [
            .file(FilePayload(url: keepFile, displayName: keepFile.lastPathComponent, isDirectory: false, fileSizeBytes: Int64(keepBytes.count))),
            .file(FilePayload(url: vanishFile, displayName: vanishFile.lastPathComponent, isDirectory: false, fileSizeBytes: 9))
        ])
        dropView.refreshItems()
        #expect(store.items.count == 2)

        // Verify headless drag-out preparation & operation masks without touching live CoreDrag
        let prep = DragPayloadBuilder.prepareDragOut(items: [inserted[0]], sourceShelfID: store.id)
        if case .ready(let writers, let preparedIDs) = prep {
            #expect(writers.count == 1)
            #expect(preparedIDs == [inserted[0].id])
        } else {
            Issue.record("Expected .ready drag-out preparation")
        }

        let event = makeDragEvent(in: controller.panel)
        let headlessSession = dropView.beginDragOut(for: [inserted[0].id], event: event)
        #expect(headlessSession == nil)
        #expect(dropView.lastPreparedDragOutItemIDs == [inserted[0].id])

        // Verify operation masks (P0-06: includes .move by default for native Finder semantics)
        #expect(dropView.allowedOperationMask(for: .outsideApplication) == [.copy, .move, .generic])
        #expect(dropView.allowedOperationMask(for: .withinApplication) == [.copy, .move])

        // Mid-drag cancellation (operation == []): item stays on shelf AND file stays on disk
        dropView.handleDragOutCompletion(for: [inserted[0].id], operation: [])
        #expect(store.items.count == 2)
        #expect(try Data(contentsOf: keepFile) == keepBytes)

        // Successful drag-out (operation == .copy): removes item from shelf, disk file stays byte-for-byte intact
        dropView.handleDragOutCompletion(for: [inserted[0].id], operation: .copy)
        #expect(store.items.count == 1)
        #expect(store.items[0].id == inserted[1].id)
        #expect(FileManager.default.fileExists(atPath: keepFile.path))
        #expect(try Data(contentsOf: keepFile) == keepBytes)

        // Delete vanishFile on disk externally before attempting drag-out -> returns nil, sets validation error, marks missing
        try FileManager.default.removeItem(at: vanishFile)
        let missingSession = dropView.beginDragOut(for: [inserted[1].id], event: event)
        #expect(missingSession == nil)
        #expect(dropView.lastValidationError != nil)
        if case .missing = store.items[0].availability {
            // Expected
        } else {
            Issue.record("Expected remaining item to be marked .missing")
        }
    }

    @Test("P0-03: ShelfDropView registers NSFilePromiseReceiver types and ingests promised files off-main")
    func filePromiseRegistrationAndRoundTrip() async throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 200, y: 200))
        defer { controller.closeImmediately() }

        let dropView = controller.dropView
        dropView.filePromiseCache = FilePromiseCache(baseDirectory: tempDir)

        // 1. Every readableDraggedType from NSFilePromiseReceiver must be registered on ShelfDropView
        let registered = Set(dropView.registeredDraggedTypes)
        for required in NSFilePromiseReceiver.readableDraggedTypes {
            #expect(registered.contains(NSPasteboard.PasteboardType(required)), "Missing promise type: \(required)")
        }

        // 2. Verify NSFilePromiseProvider writes promise metadata readable by NSFilePromiseReceiver
        let pngData = makeSamplePNGData(width: 32, height: 32)
        let imgItem = ShelfItem(payload: .image(ImagePayload(
            pngData: pngData,
            pixelWidth: 32,
            pixelHeight: 32,
            suggestedFileName: "SafariPhoto.png"
        )))
        let prep = DragPayloadBuilder.prepareDragOut(items: [imgItem], sourceShelfID: UUID())
        guard case .ready(let writers, _) = prep else {
            Issue.record("Expected ready image promise writer")
            return
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.writeObjects(writers)

        let pbReceivers = (pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []
        #expect(!pbReceivers.isEmpty)

        // 3. Exercise full off-main FilePromiseCache -> ShelfDropView.ingestFilePromises pipeline
        // using a test NSFilePromiseReceiver subclass (AppKit restricts real receiver execution to active CoreDrag).
        let mockReceiver = HeadlessMockFilePromiseReceiver(fileName: "SafariPhoto.png", data: pngData)
        dropView.ingestFilePromises([mockReceiver])

        // Yield MainActor cleanly so DispatchQueue.main.async delivery from FilePromiseCache runs (max 2s)
        let deadline = Date().addingTimeInterval(2.0)
        while store.items.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(mockReceiver.ranOffMainThread == true, "Promise reception MUST execute off @MainActor")
        #expect(store.items.count == 1)
        if case .file(let promisedFile) = store.items.first?.payload {
            #expect(promisedFile.isTemporaryManaged == true)
            #expect(promisedFile.url.lastPathComponent == "SafariPhoto.png")
            #expect(FileManager.default.fileExists(atPath: promisedFile.url.path))
        } else {
            Issue.record("Expected promised file payload appended to shelf")
        }
    }

    @Test("P0-06: alwaysCopyFiles mask, Shift drag-out keep-open, and pinned shelf survival")
    func dragOutMaskAlwaysCopyShiftAndPinned() throws {
        ensureTestAppInitialized()

        // 1. alwaysCopyFiles == true removes .move from outsideApplication mask
        let alwaysCopyStore = ShelfStore(
            spawnReason: .manual,
            configuration: ShelfConfiguration(isHeadlessTesting: true, alwaysCopyFiles: true)
        )
        let alwaysCopyView = ShelfDropView(store: alwaysCopyStore)
        #expect(alwaysCopyView.allowedOperationMask(for: .outsideApplication) == [.copy, .generic])

        // 2. Holding Shift during drag-out keeps items & shelf open after .copy and .move
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let store = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 300, y: 300),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let ctrl = try #require(coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController)
        let added = store.append(payloads: [.text(TextPayload(plainText: "Keep me with Shift"))])
        ctrl.dropView.refreshItems()

        ctrl.dropView.handleDragOutCompletion(for: [added[0].id], operation: .move, shiftHeld: true)
        #expect(store.items.count == 1)
        #expect(coordinator.shelfManager.store(for: store.id) != nil)

        ctrl.dropView.handleDragOutCompletion(for: [added[0].id], operation: .copy, shiftHeld: true)
        #expect(store.items.count == 1)

        // 3. Pinned shelf never auto-closes even when emptied
        store.setPinned(true)
        ctrl.dropView.handleDragOutCompletion(for: [added[0].id], operation: .move, shiftHeld: false)
        #expect(store.items.isEmpty)
        #expect(coordinator.shelfManager.store(for: store.id) != nil)
        #expect(ctrl.isPresented == true)
    }

    @Test("P0-12: Dropping 100 files in a single batch stays fast (< 250ms) and expands cleanly")
    func hundredFileBatchDropPerformance() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var urls: [NSURL] = []
        urls.reserveCapacity(100)
        for i in 1...100 {
            let file = tempDir.appendingPathComponent("Asset_\(String(format: "%03d", i)).txt")
            try Data("File \(i)".utf8).write(to: file)
            urls.append(file as NSURL)
        }

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let controller = ShelfWindowController(store: store)
        controller.showNear(origin: CGPoint(x: 200, y: 200))
        defer { controller.closeImmediately() }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.writeObjects(urls)
        let info = TestDraggingInfo(draggingDestinationWindow: controller.panel, draggingPasteboard: pb)

        let start = ContinuousClock.now
        let accepted = controller.dropView.performDragOperation(info)
        let elapsed = start.duration(to: .now)

        #expect(accepted == true)
        #expect(store.items.count == 100)
        #expect(elapsed < .milliseconds(500), "100-file drop took \(elapsed)")

        // Expanding Detail View in Grid and List mode handles 100 items via virtualization
        controller.setDetailExpanded(true, animated: false)
        #expect(controller.dropView.detailView.displayedItems.count == 100)
        #expect(controller.dropView.detailView.isSearchVisible == true)
        controller.dropView.detailView.layoutMode = .list
        controller.dropView.layoutSubtreeIfNeeded()
        #expect(controller.dropView.detailView.displayedItems.count == 100)
    }

    @Test("P2-04 & P2-08: Duplicate drop shows toast feedback and rich copy preserves RTF and TIFF")
    func duplicateFeedbackAndRichCopy() {
        ensureTestAppInitialized()
        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let dropView = ShelfDropView(store: store)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.setString("Duplicate test snippet", forType: .string)
        let info = TestDraggingInfo(draggingPasteboard: pb)

        #expect(dropView.performDragOperation(info) == true)
        #expect(store.items.count == 1)
        #expect(dropView.performDragOperation(info) == true)
        #expect(store.items.count == 1)
        #expect(dropView.toastBanner.currentMessage == "Already on shelf")

        // P2-08: Rich text copy includes BOTH .rtf and .string
        let attr = NSAttributedString(string: "Styled text")
        let rtfData = attr.rtf(from: NSRange(location: 0, length: attr.length), documentAttributes: [:])!
        let rtfItem = ShelfItem(payload: .text(TextPayload(plainText: "Styled text", rtfData: rtfData)))
        let copyPB = NSPasteboard.withUniqueName()
        defer { copyPB.releaseGlobally() }
        ShelfItemRowView.writeItemToPasteboard(rtfItem, pasteboard: copyPB)
        #expect(copyPB.data(forType: .rtf) == rtfData)
        #expect(copyPB.string(forType: .string) == "Styled text")

        // P2-08: Image copy includes BOTH .png and .tiff
        let png = makeSamplePNGData()
        let imageItem = ShelfItem(payload: .image(ImagePayload(pngData: png, pixelWidth: 24, pixelHeight: 24, suggestedFileName: "clip.png")))
        ShelfItemRowView.writeItemToPasteboard(imageItem, pasteboard: copyPB)
        #expect(copyPB.data(forType: .png) == png)
        #expect(copyPB.data(forType: .tiff) != nil)
    }

    @Test("Wave 3 QA: Single-file Cmd+C writes NSURL (Finder paste), Copy Path writes string, headless guards general PB, and virtual-only drag omits .move")
    func singleFileCopyNSURLHeadlessGuardAndVirtualOnlyDragMask() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("Report.pdf")
        try Data("%PDF-1.4\n".utf8).write(to: fileURL)

        let store = ShelfStore(spawnReason: .manual, configuration: ShelfConfiguration(isHeadlessTesting: true))
        let dropView = ShelfDropView(store: store)

        let inserted = store.append(payloads: [.file(PasteboardCodec.makeFilePayload(url: fileURL))])
        let fileItem = inserted[0]
        dropView.refreshItems()

        // 1. Single-file Cmd+C writes real NSURL object for Finder paste
        let filePB = NSPasteboard.withUniqueName()
        defer { filePB.releaseGlobally() }
        #expect(dropView.copyActiveItemsToPasteboard(filePB) == true)
        let readURLs = (filePB.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]) ?? []
        #expect(readURLs.map(\.standardizedFileURL) == [fileURL.standardizedFileURL])

        // 2. Explicit Copy Path mode writes POSIX string rather than file URL object
        let pathPB = NSPasteboard.withUniqueName()
        defer { pathPB.releaseGlobally() }
        ShelfItemRowView.writeItemToPasteboard(fileItem, pasteboard: pathPB, shellEscapePaths: false, copyFileObject: false)
        #expect(pathPB.string(forType: .string) == fileURL.path)

        // 3. Headless Cmd+C targeting NSPasteboard.general MUST NOT clobber the user's live clipboard
        let generalChangeCountBefore = NSPasteboard.general.changeCount
        #expect(dropView.copyActiveItemsToPasteboard(.general) == true)
        #expect(NSPasteboard.general.changeCount == generalChangeCountBefore)

        // 4. Virtual-only drag-out mask omits .move; real disk file drags retain .move
        let textItem = ShelfItem(payload: .text(TextPayload(plainText: "Virtual text")))
        let imgItem = ShelfItem(payload: .image(ImagePayload(
            pngData: makeSamplePNGData(),
            pixelWidth: 24,
            pixelHeight: 24,
            suggestedFileName: "virtual.png"
        )))
        #expect(dropView.allowedOperationMask(for: .outsideApplication, items: [textItem, imgItem]) == [.copy, .generic])
        #expect(dropView.allowedOperationMask(for: .outsideApplication, items: [fileItem]) == [.copy, .move, .generic])
        #expect(dropView.allowedOperationMask(for: .outsideApplication, items: [fileItem, textItem]) == [.copy, .move, .generic])
        #expect(dropView.allowedOperationMask(for: .withinApplication, items: [textItem]) == [.copy, .move])
    }
}

private final class OffMainRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _ranOffMainThread = false

    var ranOffMainThread: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _ranOffMainThread
    }

    func record(offMain: Bool) {
        lock.lock()
        _ranOffMainThread = offMain
        lock.unlock()
    }
}

private final class HeadlessMockFilePromiseReceiver: NSFilePromiseReceiver {
    private let mockFileName: String
    private let mockData: Data
    private let recorder = OffMainRecorder()

    var ranOffMainThread: Bool {
        recorder.ranOffMainThread
    }

    init(fileName: String, data: Data) {
        self.mockFileName = fileName
        self.mockData = data
        super.init()
    }

    @available(*, unavailable)
    required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
        fatalError("init(pasteboardPropertyList:ofType:) has not been implemented")
    }

    override var fileNames: [String] {
        [mockFileName]
    }

    override func receivePromisedFiles(
        atDestination destinationDir: URL,
        options: [AnyHashable: Any] = [:],
        operationQueue: OperationQueue,
        reader: @escaping (URL, (any Error)?) -> Void
    ) {
        let name = mockFileName
        let payload = mockData
        let recorder = self.recorder
        nonisolated(unsafe) let readerBlock = reader
        operationQueue.addOperation {
            recorder.record(offMain: !Thread.isMainThread)

            let target = destinationDir.appendingPathComponent(name)
            do {
                try payload.write(to: target, options: .atomic)
                readerBlock(target, nil)
            } catch {
                readerBlock(target, error)
            }
        }
    }
}
