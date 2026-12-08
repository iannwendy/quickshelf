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

        // Verify operation masks
        #expect(dropView.allowedOperationMask(for: .outsideApplication) == [.copy, .generic])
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
}
