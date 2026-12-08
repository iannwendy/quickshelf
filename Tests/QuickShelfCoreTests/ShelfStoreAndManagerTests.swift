import CoreGraphics
import Foundation
import Testing
@testable import QuickShelfCore

@MainActor
private final class SpyStoreDelegate: ShelfStoreDelegate {
    var changeCount = 0
    var closeRequestCount = 0

    func shelfStoreDidChange(_ store: ShelfStore) {
        changeCount += 1
    }

    func shelfStoreDidRequestClose(_ store: ShelfStore) {
        closeRequestCount += 1
    }
}

@MainActor
private final class MockPresenter: ShelfPresenter {
    let shelfID: ShelfID
    var currentFrame: CGRect
    var showOrigins: [CGPoint] = []
    var closeCount = 0
    var flashedErrors: [String] = []
    var storeChangeUpdateCount = 0

    init(store: ShelfStore, size: CGSize) {
        self.shelfID = store.id
        self.currentFrame = CGRect(origin: .zero, size: size)
    }

    func showNear(origin: CGPoint) {
        currentFrame.origin = origin
        showOrigins.append(origin)
    }

    func closeImmediately() {
        closeCount += 1
    }

    func flashValidationError(_ message: String) {
        flashedErrors.append(message)
    }

    func updateForStoreChange() {
        storeChangeUpdateCount += 1
    }
}

@MainActor
private final class MockPresenterFactory: ShelfPresenterFactory {
    let panelSize: CGSize
    var createdPresenters: [ShelfID: MockPresenter] = [:]

    init(panelSize: CGSize = CGSize(width: 280, height: 220)) {
        self.panelSize = panelSize
    }

    func makePresenter(for store: ShelfStore) -> any ShelfPresenter {
        let presenter = MockPresenter(store: store, size: panelSize)
        createdPresenters[store.id] = presenter
        return presenter
    }
}

@Suite("ShelfStore and ShelfManager Tests")
@MainActor
struct ShelfStoreAndManagerTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("ShelfStore lifecycle transitions, deduplication, and auto-close when populated becomes empty")
    func storeLifecycleAndDeduplication() {
        let store = ShelfStore(spawnReason: .shake)
        let delegate = SpyStoreDelegate()
        store.delegate = delegate

        #expect(store.state == .awaitingInitialDrop(reason: .shake))
        #expect(store.items.isEmpty)

        let url = URL(string: "https://example.com/docs")!
        let inserted1 = store.append(payloads: [
            .url(URLPayload(url: url, title: "Docs")),
            .url(URLPayload(url: url, title: "Duplicate Docs")),
            .text(TextPayload(plainText: "Xin chào QuickShelf"))
        ])
        #expect(inserted1.count == 2)
        #expect(store.state == .populated)
        #expect(store.items.count == 2)

        // Remove first item -> remains populated
        let removed = store.removeItem(id: inserted1[0].id)
        #expect(removed?.id == inserted1[0].id)
        #expect(store.state == .populated)
        #expect(delegate.closeRequestCount == 0)

        // Remove last item -> transitions to .closing and notifies delegate
        store.removeItems(ids: [inserted1[1].id])
        #expect(store.items.isEmpty)
        #expect(store.state == .closing)
        #expect(delegate.closeRequestCount == 1)

        // Appending after closing is ignored
        let ignored = store.append(payloads: [.text(TextPayload(plainText: "After close"))])
        #expect(ignored.isEmpty)
    }

    @Test("P0-01: Appending same Vietnamese file once as NFC and once as NFD deduplicates to 1 item")
    func deduplicatesNFCAndNFDFilePaths() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let nfcName = "Báo cáo tổng kết.txt".precomposedStringWithCanonicalMapping
        let nfdName = "Báo cáo tổng kết.txt".decomposedStringWithCanonicalMapping
        let nfcURL = tempDir.appendingPathComponent(nfcName)
        let nfdURL = tempDir.appendingPathComponent(nfdName)
        try Data("Vietnamese content".utf8).write(to: nfcURL)

        let store = ShelfStore(spawnReason: .manual)
        let first = store.append(payloads: [
            .file(FilePayload(url: nfcURL, displayName: nfcName, isDirectory: false, fileSizeBytes: 18))
        ])
        let second = store.append(payloads: [
            .file(FilePayload(url: nfdURL, displayName: nfdName, isDirectory: false, fileSizeBytes: 18))
        ])

        #expect(first.count == 1)
        #expect(second.isEmpty)
        #expect(store.items.count == 1)
    }

    @Test("P0-12: Precomputed CryptoKit SHA256 contentHash on ImagePayload & TextPayload is O(1) and deterministic")
    func precomputedSHA256ContentHashes() {
        let bytesA = Data(repeating: 0xAB, count: 65_536)
        let bytesB = Data(repeating: 0xCD, count: 65_536)
        let img1 = ImagePayload(pngData: bytesA, pixelWidth: 100, pixelHeight: 100, suggestedFileName: "a.png")
        let img2 = ImagePayload(pngData: bytesA, pixelWidth: 100, pixelHeight: 100, suggestedFileName: "b.png")
        let img3 = ImagePayload(pngData: bytesB, pixelWidth: 100, pixelHeight: 100, suggestedFileName: "c.png")

        #expect(img1.contentHash.count == 64)
        #expect(img1.contentHash == img2.contentHash)
        #expect(img1.contentHash != img3.contentHash)

        let txtPlain = TextPayload(plainText: "Hello", rtfData: nil)
        let txtRich = TextPayload(plainText: "Hello", rtfData: Data("{\\rtf1 Hello}".utf8))
        #expect(txtPlain.contentHash.count == 64)
        #expect(txtPlain.contentHash != txtRich.contentHash)
    }

    @Test("Smart summary titles, custom name, metadata totals, and replaceFileURL")
    func smartSummaryTitlesAndMetadata() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imgA = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("a.png"), displayName: "a.png", isDirectory: false, fileSizeBytes: 100)))
        let imgB = ShelfItem(payload: .image(ImagePayload(pngData: Data([1, 2, 3]), pixelWidth: 10, pixelHeight: 10, suggestedFileName: "b.png")))
        #expect(ShelfItem.smartSummaryTitle(for: []) == "Drop Files Here")
        #expect(ShelfItem.smartSummaryTitle(for: [imgA]) == "a.png")
        #expect(ShelfItem.smartSummaryTitle(for: [imgA, imgB]) == "2 Images")

        let pdf1 = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("1.pdf"), displayName: "1.pdf", isDirectory: false, fileSizeBytes: 500)))
        let pdf2 = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("2.pdf"), displayName: "2.pdf", isDirectory: false, fileSizeBytes: 700)))
        let pdf3 = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("3.pdf"), displayName: "3.pdf", isDirectory: false, fileSizeBytes: 800)))
        #expect(ShelfItem.smartSummaryTitle(for: [pdf1, pdf2, pdf3]) == "3 PDFs")

        let dir1 = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("d1", isDirectory: true), displayName: "d1", isDirectory: true, fileSizeBytes: nil)))
        let dir2 = ShelfItem(payload: .file(FilePayload(url: tempDir.appendingPathComponent("d2", isDirectory: true), displayName: "d2", isDirectory: true, fileSizeBytes: nil)))
        #expect(ShelfItem.smartSummaryTitle(for: [dir1, dir2]) == "2 Folders")

        let link1 = ShelfItem(payload: .url(URLPayload(url: URL(string: "https://a.com")!, title: "A")))
        let link2 = ShelfItem(payload: .url(URLPayload(url: URL(string: "https://b.com")!, title: "B")))
        #expect(ShelfItem.smartSummaryTitle(for: [link1, link2]) == "2 Links")

        let txt1 = ShelfItem(payload: .text(TextPayload(plainText: "One")))
        let txt2 = ShelfItem(payload: .text(TextPayload(plainText: "Two")))
        let txt3 = ShelfItem(payload: .text(TextPayload(plainText: "Three")))
        #expect(ShelfItem.smartSummaryTitle(for: [txt1, txt2, txt3]) == "3 Text Snippets")

        #expect(ShelfItem.smartSummaryTitle(for: [imgA, pdf1, link1, txt1]) == "4 Items")

        // Store metadata & replaceFileURL
        let origFile = tempDir.appendingPathComponent("old.txt")
        let renamedFile = tempDir.appendingPathComponent("new.txt")
        try Data("hello world".utf8).write(to: origFile)
        try Data("hello world updated!".utf8).write(to: renamedFile)

        let store = ShelfStore(spawnReason: .manual)
        let inserted = store.append(payloads: [
            .file(PasteboardCodec.makeFilePayload(url: origFile))
        ])
        #expect(store.displayTitle == "old.txt")
        #expect(store.totalFileSizeBytes == 11)

        store.setCustomName("Deck Assets")
        #expect(store.displayTitle == "Deck Assets")
        store.setColor(.purple)
        #expect(store.color == .purple)
        store.setDockEdge(.right)
        #expect(store.dockEdge == .right)

        store.replaceFileURL(itemID: inserted[0].id, newURL: renamedFile)
        #expect(store.totalFileSizeBytes == 20)
        store.setCustomName("   ") // clears custom name -> reverts to smart title
        #expect(store.displayTitle == "new.txt")
    }

    @Test("Removing items or clearing shelf NEVER deletes or modifies files on disk")
    func removeAndClearPreserveOriginalFilesOnDisk() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("Tài liệu quan trọng.txt")
        let originalBytes = Data("Nội dung gốc không được phép mất.".utf8)
        try originalBytes.write(to: fileURL)

        let nestedDir = tempDir.appendingPathComponent("Thư mục gốc", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let nestedFile = nestedDir.appendingPathComponent("inside.bin")
        let nestedBytes = Data([0x01, 0x02, 0x03, 0xFF])
        try nestedBytes.write(to: nestedFile)

        let store = ShelfStore(spawnReason: .manual)
        let delegate = SpyStoreDelegate()
        store.delegate = delegate

        let inserted = store.append(payloads: [
            .file(FilePayload(url: fileURL, displayName: fileURL.lastPathComponent, isDirectory: false, fileSizeBytes: Int64(originalBytes.count))),
            .file(FilePayload(url: nestedDir, displayName: nestedDir.lastPathComponent, isDirectory: true, fileSizeBytes: nil))
        ])
        #expect(inserted.count == 2)

        store.removeItem(id: inserted[0].id)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        #expect(try Data(contentsOf: fileURL) == originalBytes)

        store.clearAll()
        #expect(store.state == .closing)
        #expect(delegate.closeRequestCount == 1)
        #expect(FileManager.default.fileExists(atPath: nestedDir.path))
        #expect(try Data(contentsOf: nestedFile) == nestedBytes)
    }

    @Test("P1-06: clearAll(keepOpen: true) and pinned shelves stay open when emptied without touching disk")
    func clearAllKeepOpenAndPinnedProtection() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("KeepMe.txt")
        try Data("Safe on disk".utf8).write(to: fileURL)

        let store = ShelfStore(spawnReason: .shake)
        let delegate = SpyStoreDelegate()
        store.delegate = delegate

        store.append(payloads: [.file(PasteboardCodec.makeFilePayload(url: fileURL))])
        store.clearAll(keepOpen: true)
        #expect(store.items.isEmpty)
        #expect(store.state == .awaitingInitialDrop(reason: .manual))
        #expect(delegate.closeRequestCount == 0)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        // Pinned shelf never auto-closes on removeItem, removeItems, clearAll(), or grace timeout
        let pinnedStore = ShelfStore(spawnReason: .shake, isPinned: true)
        let pinnedDelegate = SpyStoreDelegate()
        pinnedStore.delegate = pinnedDelegate

        pinnedStore.handleEmptyGraceTimeout()
        #expect(pinnedDelegate.closeRequestCount == 0)

        let added = pinnedStore.append(payloads: [.text(TextPayload(plainText: "Pinned item"))])
        pinnedStore.removeItem(id: added[0].id)
        #expect(pinnedStore.items.isEmpty)
        #expect(pinnedStore.state == .awaitingInitialDrop(reason: .manual))
        #expect(pinnedDelegate.closeRequestCount == 0)

        pinnedStore.append(payloads: [.text(TextPayload(plainText: "Pinned item 2"))])
        pinnedStore.clearAll(keepOpen: false)
        #expect(pinnedStore.items.isEmpty)
        #expect(pinnedStore.state == .awaitingInitialDrop(reason: .manual))
        #expect(pinnedDelegate.closeRequestCount == 0)
    }

    @Test("Grace timeout closes empty shake-spawned shelf, ignores manual and populated shelves")
    func graceTimeoutAndManualLifecycle() {
        let shakeStore = ShelfStore(spawnReason: .shake)
        let shakeDelegate = SpyStoreDelegate()
        shakeStore.delegate = shakeDelegate
        shakeStore.clearAll() // clearAll on awaitingInitialDrop keeps it open
        #expect(shakeStore.state == .awaitingInitialDrop(reason: .shake))
        #expect(shakeDelegate.closeRequestCount == 0)

        shakeStore.handleEmptyGraceTimeout()
        #expect(shakeStore.state == .closing)
        #expect(shakeDelegate.closeRequestCount == 1)

        // Manual shelf stays open after grace timeout call
        let manualStore = ShelfStore(spawnReason: .manual)
        let manualDelegate = SpyStoreDelegate()
        manualStore.delegate = manualDelegate
        manualStore.handleEmptyGraceTimeout()
        #expect(manualStore.state == .awaitingInitialDrop(reason: .manual))
        #expect(manualDelegate.closeRequestCount == 0)

        manualStore.requestClose()
        manualStore.requestClose() // idempotent
        #expect(manualStore.state == .closing)
        #expect(manualDelegate.closeRequestCount == 1)

        // Populated shake shelf ignores grace timeout
        let populatedShake = ShelfStore(spawnReason: .shake)
        let populatedDelegate = SpyStoreDelegate()
        populatedShake.delegate = populatedDelegate
        populatedShake.append(payloads: [.text(TextPayload(plainText: "kept"))])
        populatedShake.handleEmptyGraceTimeout()
        #expect(populatedShake.state == .populated)
        #expect(populatedDelegate.closeRequestCount == 0)
    }

    @Test("Item missing/available updates and symlink-safe revalidateFiles")
    func markItemMissingAndRevalidateFiles() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existingFile = tempDir.appendingPathComponent("alive.txt")
        try Data("ok".utf8).write(to: existingFile)

        let doomedFile = tempDir.appendingPathComponent("doomed.txt")
        try Data("bye".utf8).write(to: doomedFile)

        let brokenLink = tempDir.appendingPathComponent("dangling.txt")
        try FileManager.default.createSymbolicLink(at: brokenLink, withDestinationURL: tempDir.appendingPathComponent("nope.txt"))

        let store = ShelfStore(spawnReason: .manual)
        let items = store.append(payloads: [
            .file(PasteboardCodec.makeFilePayload(url: existingFile)),
            .file(PasteboardCodec.makeFilePayload(url: doomedFile)),
            .file(PasteboardCodec.makeFilePayload(url: brokenLink))
        ])
        #expect(items.count == 3)

        try FileManager.default.removeItem(at: doomedFile)
        let missing = store.revalidateFiles()
        #expect(missing == [items[1].id])
        #expect(store.items[0].availability == .available)
        if case .missing = store.items[1].availability {
            // expected
        } else {
            Issue.record("Expected doomed file to be marked .missing")
        }
        #expect(store.items[2].availability == .available) // broken symlink still exists via lstat

        store.markItemAvailable(id: items[1].id)
        #expect(store.items[1].availability == .available)
    }

    @Test("ShelfManager opens independent shelves, evicts oldest at maxSimultaneousShelves, and closes cleanly")
    func managerMultiShelfAndEviction() {
        let config = ShelfConfiguration(maxSimultaneousShelves: 3)
        let factory = MockPresenterFactory(panelSize: config.defaultPanelSize)
        let manager = ShelfManager(configuration: config, presenterFactory: factory)

        var countHistory: [Int] = []
        manager.onShelvesCountChanged = { countHistory.append($0) }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let s1 = manager.openShelf(reason: .shake, cursorLocation: CGPoint(x: 500, y: 500), visibleFrame: visible)
        let s2 = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 500, y: 500), visibleFrame: visible)
        let s3 = manager.openShelf(reason: .shake, cursorLocation: CGPoint(x: 500, y: 500), visibleFrame: visible)

        #expect(manager.orderedShelfIDs == [s1.id, s2.id, s3.id])
        #expect(manager.stores.count == 3)
        #expect(countHistory == [1, 2, 3])

        // Verify cascading origins differ
        let o1 = factory.createdPresenters[s1.id]!.currentFrame.origin
        let o2 = factory.createdPresenters[s2.id]!.currentFrame.origin
        let o3 = factory.createdPresenters[s3.id]!.currentFrame.origin
        #expect(hypot(o1.x - o2.x, o1.y - o2.y) >= 24.0)
        #expect(hypot(o2.x - o3.x, o2.y - o3.y) >= 24.0)

        // Opening 4th evicts s1
        let s4 = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 700, y: 500), visibleFrame: visible)
        #expect(manager.store(for: s1.id) == nil)
        #expect(manager.presenter(for: s1.id) == nil)
        #expect(factory.createdPresenters[s1.id]?.closeCount == 1)
        #expect(manager.orderedShelfIDs == [s2.id, s3.id, s4.id])

        // Populating s2 then emptying closes s2 automatically via ShelfStoreDelegate
        let items = s2.append(payloads: [.text(TextPayload(plainText: "Item A"))])
        s2.removeItem(id: items[0].id)
        #expect(manager.store(for: s2.id) == nil)
        #expect(factory.createdPresenters[s2.id]?.closeCount == 1)
        #expect(manager.orderedShelfIDs == [s3.id, s4.id])

        // closeAllShelves clears remaining
        manager.closeAllShelves()
        #expect(manager.stores.isEmpty)
        #expect(manager.orderedShelfIDs.isEmpty)
        #expect(factory.createdPresenters[s3.id]?.closeCount == 1)
        #expect(factory.createdPresenters[s4.id]?.closeCount == 1)
    }

    @Test("P1-07: ShelfManager pinned-safe eviction prefers empty unpinned -> populated unpinned and NEVER evicts pinned")
    func managerPinnedSafeEviction() {
        let config = ShelfConfiguration(maxSimultaneousShelves: 3)
        let manager = ShelfManager(configuration: config)
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let pinnedOldest = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 300, y: 300), visibleFrame: visible, isPinned: true)
        let populatedMiddle = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 400, y: 300), visibleFrame: visible)
        populatedMiddle.append(payloads: [.text(TextPayload(plainText: "Important"))])
        let emptyNewest = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 500, y: 300), visibleFrame: visible)

        // Opening 4th shelf MUST evict emptyNewest (oldest empty unpinned), preserving pinnedOldest & populatedMiddle!
        let s4 = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 600, y: 300), visibleFrame: visible)
        #expect(manager.store(for: pinnedOldest.id) != nil)
        #expect(manager.store(for: populatedMiddle.id) != nil)
        #expect(manager.store(for: emptyNewest.id) == nil)
        #expect(manager.store(for: s4.id) != nil)

        // Populate s4 and pin populatedMiddle & s4 -> ALL 3 shelves are now pinned; opening 5th must NOT evict any pinned shelf!
        populatedMiddle.setPinned(true)
        s4.setPinned(true)
        let s5 = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 700, y: 300), visibleFrame: visible)
        #expect(manager.store(for: pinnedOldest.id) != nil)
        #expect(manager.store(for: populatedMiddle.id) != nil)
        #expect(manager.store(for: s4.id) != nil)
        #expect(manager.store(for: s5.id) != nil)
    }

    @Test("ShelfManager records snapshots on close and restores snapshots counting missing files")
    func managerSnapshotCaptureAndRestore() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keptFile = tempDir.appendingPathComponent("kept.txt")
        let deletedFile = tempDir.appendingPathComponent("deleted.txt")
        try Data("kept".utf8).write(to: keptFile)
        try Data("deleted".utf8).write(to: deletedFile)

        let manager = ShelfManager()
        var capturedSnapshots: [ShelfSnapshot] = []
        manager.onShelfClosedWithSnapshot = { capturedSnapshots.append($0) }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = manager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: visible,
            color: .blue,
            customName: "Project Bundle"
        )
        store.append(payloads: [
            .file(PasteboardCodec.makeFilePayload(url: keptFile)),
            .file(PasteboardCodec.makeFilePayload(url: deletedFile)),
            .url(URLPayload(url: URL(string: "https://swift.org")!, title: "Swift"))
        ])

        manager.closeShelf(id: store.id)
        #expect(capturedSnapshots.count == 1)
        let snapshot = try #require(capturedSnapshots.first)
        #expect(snapshot.color == .blue)
        #expect(snapshot.customName == "Project Bundle")
        #expect(snapshot.items.count == 3)

        // Delete one file before restoring snapshot
        try FileManager.default.removeItem(at: deletedFile)

        let restored = manager.openShelf(from: snapshot, cursorLocation: CGPoint(x: 500, y: 500), visibleFrame: visible)
        #expect(restored.missingCount == 1)
        #expect(restored.store.items.count == 2)
        #expect(restored.store.color == .blue)
        #expect(restored.store.customName == "Project Bundle")
    }

    @Test("QA P0: autoDismissEmptyShelf == false keeps empty shake shelf open on grace timeout")
    func autoDismissDisabledPreventsEmptyGraceClose() {
        let config = ShelfConfiguration(autoDismissEmptyShelf: false, emptyShakeGraceDuration: 0.0)
        let store = ShelfStore(spawnReason: .shake, configuration: config)
        let delegate = SpyStoreDelegate()
        store.delegate = delegate

        store.handleEmptyGraceTimeout()
        #expect(store.state == .awaitingInitialDrop(reason: .shake))
        #expect(delegate.closeRequestCount == 0)
    }

    @Test("QA P0: ShelfManager.onShelfStoreChanged fires on open-shelf edits for live file monitor & pinned sync")
    func managerEmitsOnShelfStoreChanged() {
        let manager = ShelfManager()
        var changedStoreIDs: [ShelfID] = []
        manager.onShelfStoreChanged = { store in
            changedStoreIDs.append(store.id)
        }

        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let store = manager.openShelf(reason: .manual, cursorLocation: CGPoint(x: 400, y: 400), visibleFrame: visible)
        let added = store.append(payloads: [.text(TextPayload(plainText: "Sync me"))])
        store.setPinned(true)
        store.setColor(.green)
        store.setCustomName("Synced")
        store.removeItem(id: added[0].id)

        #expect(changedStoreIDs.count == 5)
        #expect(changedStoreIDs.allSatisfy { $0 == store.id })
    }

    @Test("QA P1: Reopening a closed pinned shelf preserves snapshot.id and prevents duplicate pinnedShelves")
    func managerPreservesSnapshotIDOnReopen() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let historyStore = ShelfHistoryStore(storageURL: tempDir.appendingPathComponent("history.json"))
        let manager = ShelfManager()
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let pinned = manager.openShelf(
            reason: .manual,
            cursorLocation: CGPoint(x: 400, y: 400),
            visibleFrame: visible,
            color: .orange,
            customName: "Persistent Pinned",
            isPinned: true
        )
        pinned.append(payloads: [.text(TextPayload(plainText: "Pinned Payload"))])
        let originalID = pinned.id
        let snapshot = ShelfSnapshot(store: pinned)
        historyStore.upsertPinnedShelf(snapshot)
        #expect(historyStore.pinnedShelves.count == 1)

        // Close and reopen from snapshot -> MUST preserve originalID so upsert updates in place (no duplicate!)
        manager.closeShelf(id: originalID)
        let reopened = manager.openShelf(from: snapshot, cursorLocation: CGPoint(x: 420, y: 420), visibleFrame: visible)
        #expect(reopened.store.id == originalID)
        #expect(reopened.store.isPinned == true)

        historyStore.upsertPinnedShelf(ShelfSnapshot(store: reopened.store))
        #expect(historyStore.pinnedShelves.count == 1)
        #expect(historyStore.pinnedShelves.first?.id == originalID)

        // If snapshot.id is ALREADY open, opening again allocates a distinct ID without clobbering the open store
        let duplicateOpen = manager.openShelf(from: snapshot, cursorLocation: CGPoint(x: 440, y: 440), visibleFrame: visible)
        #expect(duplicateOpen.store.id != originalID)
        #expect(manager.store(for: originalID) === reopened.store)
        #expect(manager.store(for: duplicateOpen.store.id) === duplicateOpen.store)
    }
}
