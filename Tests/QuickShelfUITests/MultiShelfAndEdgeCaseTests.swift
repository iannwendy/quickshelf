import AppKit
import Foundation
import Testing
@testable import QuickShelfCore
@testable import QuickShelfUI

@Suite("Multi-Shelf and Edge Case Tests", .serialized)
@MainActor
struct MultiShelfAndEdgeCaseTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfMultiEdge-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData() -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 20,
            pixelsHigh: 20,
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
        NSColor.systemPurple.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 20, height: 20)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    @Test("Two simultaneous shelves accept independent drops without cross-contamination")
    func twoSimultaneousShelvesIndependentDrops() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("Tệp khay A.txt")
        try Data("Data A".utf8).write(to: fileA)

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let storeA = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 400, y: 400), visibleFrame: visible)
        let storeB = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 400, y: 400), visibleFrame: visible)

        let ctrlA = try #require(coordinator.shelfManager.presenter(for: storeA.id) as? ShelfWindowController)
        let ctrlB = try #require(coordinator.shelfManager.presenter(for: storeB.id) as? ShelfWindowController)

        #expect(ctrlA.currentFrame.origin != ctrlB.currentFrame.origin)
        #expect(ctrlA.isPresented && ctrlB.isPresented)
        #expect(!ctrlA.panel.isVisible && !ctrlB.panel.isVisible)

        // Drop File + URL into Shelf A
        let pbA1 = NSPasteboard.withUniqueName()
        defer { pbA1.releaseGlobally() }
        pbA1.writeObjects([fileA as NSURL])
        let dropA1 = TestDraggingInfo(draggingDestinationWindow: ctrlA.panel, draggingPasteboard: pbA1)
        #expect(ctrlA.dropView.performDragOperation(dropA1) == true)

        let pbA2 = NSPasteboard.withUniqueName()
        defer { pbA2.releaseGlobally() }
        pbA2.setString("https://apple.com", forType: .URL)
        let dropA2 = TestDraggingInfo(draggingDestinationWindow: ctrlA.panel, draggingPasteboard: pbA2)
        #expect(ctrlA.dropView.performDragOperation(dropA2) == true)

        // Drop Image + Text into Shelf B
        let pbB1 = NSPasteboard.withUniqueName()
        defer { pbB1.releaseGlobally() }
        let imgItem = NSPasteboardItem()
        imgItem.setData(makeSamplePNGData(), forType: .png)
        pbB1.writeObjects([imgItem])
        let dropB1 = TestDraggingInfo(draggingDestinationWindow: ctrlB.panel, draggingPasteboard: pbB1)
        #expect(ctrlB.dropView.performDragOperation(dropB1) == true)

        let pbB2 = NSPasteboard.withUniqueName()
        defer { pbB2.releaseGlobally() }
        pbB2.setString("Ghi chú trên khay B", forType: .string)
        let dropB2 = TestDraggingInfo(draggingDestinationWindow: ctrlB.panel, draggingPasteboard: pbB2)
        #expect(ctrlB.dropView.performDragOperation(dropB2) == true)

        #expect(storeA.items.map(\.kind) == [.file, .url])
        #expect(storeB.items.map(\.kind) == [.image, .text])
    }

    @Test("Inter-shelf drag (A -> B) succeeds while self-drop (A -> A) is rejected via draggingSource and pasteboard fallback")
    func interShelfDragAndSelfDropRejection() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("Di chuyển liên khay.txt")
        let bytesA = Data("Move across shelves".utf8)
        try bytesA.write(to: fileA)

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let storeA = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 300, y: 400), visibleFrame: visible)
        let storeB = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 700, y: 400), visibleFrame: visible)

        let ctrlA = try #require(coordinator.shelfManager.presenter(for: storeA.id) as? ShelfWindowController)
        let ctrlB = try #require(coordinator.shelfManager.presenter(for: storeB.id) as? ShelfWindowController)

        let addedA = storeA.append(payloads: [
            .file(FilePayload(url: fileA, displayName: fileA.lastPathComponent, isDirectory: false, fileSizeBytes: Int64(bytesA.count))),
            .text(TextPayload(plainText: "Đoạn văn bản từ khay A")),
            .url(URLPayload(url: URL(string: "https://swift.org")!, title: "Swift"))
        ])
        ctrlA.dropView.refreshItems()

        // 1. Self-drop rejection via draggingSource for File (note: NSURL has no internalSourceShelfType!)
        let prepFile = DragPayloadBuilder.prepareDragOut(items: [addedA[0]], sourceShelfID: storeA.id)
        guard case .ready(let fileWriters, _) = prepFile else {
            Issue.record("Expected ready file writers")
            return
        }
        let pbFile = NSPasteboard.withUniqueName()
        defer { pbFile.releaseGlobally() }
        pbFile.writeObjects(fileWriters)

        let selfDropViaSource = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: pbFile,
            draggingSource: ctrlA.dropView
        )
        #expect(ctrlA.dropView.draggingEntered(selfDropViaSource) == [])
        #expect(ctrlA.dropView.performDragOperation(selfDropViaSource) == false)
        #expect(storeA.items.count == 3)

        // 2. Self-drop rejection via pasteboard internalSourceShelfType fallback (draggingSource == nil)
        let prepText = DragPayloadBuilder.prepareDragOut(items: [addedA[1]], sourceShelfID: storeA.id)
        guard case .ready(let textWriters, _) = prepText else {
            Issue.record("Expected ready text writers")
            return
        }
        let pbText = NSPasteboard.withUniqueName()
        defer { pbText.releaseGlobally() }
        pbText.writeObjects(textWriters)

        let selfDropViaPasteboard = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: pbText,
            draggingSource: nil
        )
        #expect(ctrlA.dropView.draggingEntered(selfDropViaPasteboard) == [])
        #expect(ctrlA.dropView.performDragOperation(selfDropViaPasteboard) == false)
        #expect(storeA.items.count == 3)

        // 3. Inter-shelf drag A -> B succeeds and moves item when drag session finishes
        let interDropInfo = TestDraggingInfo(
            draggingDestinationWindow: ctrlB.panel,
            draggingPasteboard: pbFile,
            draggingSource: ctrlA.dropView
        )
        #expect(!ctrlB.dropView.draggingEntered(interDropInfo).isEmpty)
        #expect(ctrlB.dropView.performDragOperation(interDropInfo) == true)
        #expect(storeB.items.count == 1)
        if case .file(let movedFile) = storeB.items[0].payload {
            #expect(movedFile.url.path == fileA.path)
        } else {
            Issue.record("Expected file item in Shelf B")
        }

        // Complete A -> B inter-shelf drag completion via handleDragOutCompletion without live CoreDrag
        ctrlA.dropView.handleDragOutCompletion(for: [addedA[0].id], operation: .move)
        #expect(storeA.items.count == 2)
        #expect(FileManager.default.fileExists(atPath: fileA.path))
        #expect(try Data(contentsOf: fileA) == bytesA)
    }

    @Test("Deleting items and clearing UI shelf never harms original files on disk")
    func deletingAndClearingPreservesFilesOnDisk() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let file1 = tempDir.appendingPathComponent("Bảo toàn 1.txt")
        let file2 = tempDir.appendingPathComponent("Bảo toàn 2.txt")
        let bytes1 = Data("Content One".utf8)
        let bytes2 = Data("Content Two".utf8)
        try bytes1.write(to: file1)
        try bytes2.write(to: file2)

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let store = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 500, y: 500),
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )
        let ctrl = try #require(coordinator.shelfManager.presenter(for: store.id) as? ShelfWindowController)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.writeObjects([file1 as NSURL, file2 as NSURL])
        let drop = TestDraggingInfo(draggingDestinationWindow: ctrl.panel, draggingPasteboard: pb)
        #expect(ctrl.dropView.performDragOperation(drop) == true)
        #expect(store.items.count == 2)

        store.removeItem(id: store.items[0].id)
        ctrl.handleDropViewUpdate()
        #expect(try Data(contentsOf: file1) == bytes1)

        store.clearAll()
        #expect(coordinator.shelfManager.store(for: store.id) == nil)
        #expect(try Data(contentsOf: file1) == bytes1)
        #expect(try Data(contentsOf: file2) == bytes2)
    }

    @Test("P0-02 & P0-07: Mixed 4-type inter-shelf drag preserves all items; self-drop blocked from detail & subviews")
    func mixedFourTypeInterShelfAndDetailSelfDropRejection() throws {
        ensureTestAppInitialized()
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("MixedTransfer.txt")
        try Data("Mixed content".utf8).write(to: fileA)

        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let storeA = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 300, y: 400), visibleFrame: visible)
        let storeB = coordinator.shelfManager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 700, y: 400), visibleFrame: visible)
        let ctrlA = try #require(coordinator.shelfManager.presenter(for: storeA.id) as? ShelfWindowController)
        let ctrlB = try #require(coordinator.shelfManager.presenter(for: storeB.id) as? ShelfWindowController)

        let added = storeA.append(payloads: [
            .file(FilePayload(url: fileA, displayName: fileA.lastPathComponent, isDirectory: false, fileSizeBytes: 13)),
            .url(URLPayload(url: URL(string: "https://developer.apple.com")!, title: "Apple")),
            .image(ImagePayload(pngData: makeSamplePNGData(), pixelWidth: 20, pixelHeight: 20, suggestedFileName: "pic.png")),
            .text(TextPayload(plainText: "Mixed transfer snippet"))
        ])
        ctrlA.handleDropViewUpdate()

        let prep = DragPayloadBuilder.prepareDragOut(items: added, sourceShelfID: storeA.id)
        guard case .ready(let writers, _) = prep else {
            Issue.record("Expected ready writers for all 4 items")
            return
        }
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.writeObjects(writers)

        // P0-07: Self-drop rejected when draggingSource is ShelfDetailView (ShelfDraggingSource)
        let selfFromDetail = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: pb,
            draggingSource: ctrlA.dropView.detailView
        )
        #expect(ctrlA.dropView.draggingEntered(selfFromDetail) == [])
        #expect(ctrlA.dropView.performDragOperation(selfFromDetail) == false)

        // P0-07: Self-drop rejected when draggingSource is a subview in the same window (e.g. compactStackView)
        let selfFromStack = TestDraggingInfo(
            draggingDestinationWindow: ctrlA.panel,
            draggingPasteboard: pb,
            draggingSource: ctrlA.dropView.compactStackView
        )
        #expect(ctrlA.dropView.draggingEntered(selfFromStack) == [])
        #expect(ctrlA.dropView.performDragOperation(selfFromStack) == false)

        // P0-02 & P0-06: Inter-shelf A -> B returns .move by default and transfers ALL 4 items intact
        let interDrop = TestDraggingInfo(
            draggingDestinationWindow: ctrlB.panel,
            draggingPasteboard: pb,
            draggingSource: ctrlA.dropView.detailView
        )
        #expect(ctrlB.dropView.draggingEntered(interDrop) == .move)
        #expect(ctrlB.dropView.performDragOperation(interDrop) == true)
        #expect(storeB.items.map(\.kind) == [.file, .url, .image, .text])
    }

    @Test("P1-03: Display unplug clamps both floating and docked shelves cleanly onto surviving screen")
    func displayUnplugRecoveryClampsFloatingAndDockedShelves() throws {
        ensureTestAppInitialized()
        let coordinator = AppCoordinator(shelfConfiguration: ShelfConfiguration(isHeadlessTesting: true))
        coordinator.start(installMenuBar: false, startShakeMonitor: false)
        defer { coordinator.stop() }

        let externalVisible = CGRect(x: 2000, y: 0, width: 1920, height: 1080)
        let storeFloating = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 3000, y: 500),
            visibleFrame: externalVisible
        )
        let storeDocked = coordinator.shelfManager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 3200, y: 500),
            visibleFrame: externalVisible
        )
        let ctrlFloating = try #require(coordinator.shelfManager.presenter(for: storeFloating.id) as? ShelfWindowController)
        let ctrlDocked = try #require(coordinator.shelfManager.presenter(for: storeDocked.id) as? ShelfWindowController)

        ctrlDocked.setVisibleFrameForTesting(externalVisible)
        ctrlDocked.dock(to: .right, animated: false)
        #expect(ctrlDocked.isDocked == true)

        // External display unplugged -> only built-in 1440x900 remains
        let surviving = CGRect(x: 0, y: 0, width: 1440, height: 900)
        ctrlFloating.clampToAvailableScreens([surviving])
        ctrlDocked.clampToAvailableScreens([surviving])

        #expect(surviving.contains(ctrlFloating.currentFrame))
        #expect(surviving.contains(ctrlDocked.currentFrame))
        #expect(ctrlDocked.currentFrame.maxX == surviving.maxX)
        #expect(ctrlDocked.currentFrame.size == ShelfAppearance.dockedTabSize)
    }
}
