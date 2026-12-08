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

    @Test("Item missing and available state updates")
    func markItemMissingAndAvailable() {
        let store = ShelfStore(spawnReason: .manual)
        let items = store.append(payloads: [.text(TextPayload(plainText: "Sample"))])
        let id = items[0].id
        #expect(store.items[0].availability == .available)

        store.markItemMissing(id: id, reason: "File not found")
        #expect(store.items[0].availability == .missing(reason: "File not found"))

        store.markItemAvailable(id: id)
        #expect(store.items[0].availability == .available)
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
}
