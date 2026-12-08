import Foundation
import Testing
@testable import QuickShelfCore

@Suite("ShelfSettings, ShelfHistoryStore & HeadlessRuntime Tests")
@MainActor
struct ShelfSettingsAndHistoryTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfSettingsHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("HeadlessRuntime detects test process and explicit isHeadlessTesting configuration")
    func headlessRuntimeDetection() {
        #expect(HeadlessRuntime.isHeadless() == true)
        #expect(HeadlessRuntime.isHeadless(configuration: ShelfConfiguration(isHeadlessTesting: true)) == true)
    }

    @Test("HotkeyBinding formats Sequoia-safe defaults and flags Option-only risk")
    func hotkeyBindingFormattingAndSequoiaRisk() {
        let defaults = ShelfSettings.defaultHotkeys
        #expect(defaults[.newEmptyShelf]?.displayString == "⌃⌥Space")
        #expect(defaults[.newClipboardShelf]?.displayString == "⌃⌥V")
        #expect(defaults[.reopenLastShelf]?.displayString == "⌃⌥R")
        #expect(defaults[.toggleVisibilityAllShelves]?.displayString == "⌃⌥H")

        for binding in defaults.values {
            #expect(binding.isSequoiaOptionOnlyRisk == false)
        }

        let optionOnly = HotkeyBinding(keyCode: 49, modifiers: HotkeyBinding.optionKeyMask)
        let optionShift = HotkeyBinding(keyCode: 49, modifiers: HotkeyBinding.optionKeyMask | HotkeyBinding.shiftKeyMask)
        let cmdOption = HotkeyBinding(keyCode: 49, modifiers: HotkeyBinding.cmdKeyMask | HotkeyBinding.optionKeyMask)

        #expect(optionOnly.isSequoiaOptionOnlyRisk == true)
        #expect(optionShift.isSequoiaOptionOnlyRisk == true)
        #expect(cmdOption.isSequoiaOptionOnlyRisk == false)
        #expect(cmdOption.displayString == "⌥⌘Space")
    }

    @Test("ShelfSettingsStore persists to injected UserDefaults suite without touching UserDefaults.standard")
    func settingsStorePersistenceAndReset() throws {
        let suiteName = "com.quickshelf.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store1 = ShelfSettingsStore(userDefaults: defaults, key: "settings.test")
        var changeCallbacks = 0
        store1.onChange = { _ in changeCallbacks += 1 }

        #expect(store1.settings.defaultShelfColor == .neutral)
        #expect(store1.settings.modifierTrigger == .shift)
        #expect(store1.settings.recentShelvesLimit == 10)
        #expect(store1.settings.ignoredBundleIdentifiers.contains("com.figma.Desktop"))

        store1.update { s in
            s.defaultShelfColor = .purple
            s.alwaysCopyFiles = true
            s.keepShelfOpenAfterDrag = true
            s.shakeSensitivity = .high
            s.modifierTrigger = .option
            s.recentShelvesLimit = 20
        }
        #expect(changeCallbacks == 1)

        // No-op update does not trigger redundant onChange
        store1.update { _ in }
        #expect(changeCallbacks == 1)

        // Reload in a fresh store using the same injected suite
        let store2 = ShelfSettingsStore(userDefaults: defaults, key: "settings.test")
        #expect(store2.settings.defaultShelfColor == .purple)
        #expect(store2.settings.alwaysCopyFiles == true)
        #expect(store2.settings.keepShelfOpenAfterDrag == true)
        #expect(store2.settings.shakeSensitivity == .high)
        #expect(store2.settings.modifierTrigger == .option)
        #expect(store2.settings.recentShelvesLimit == 20)

        let shakeCfg = store2.settings.makeShakeConfiguration()
        #expect(shakeCfg == ShakeSensitivity.high.shakeConfiguration)

        let shelfCfg = store2.settings.makeShelfConfiguration(isHeadlessTesting: true)
        #expect(shelfCfg.alwaysCopyFiles == true)
        #expect(shelfCfg.keepShelfOpenAfterDrag == true)
        #expect(shelfCfg.defaultColor == .purple)
        #expect(shelfCfg.isHeadlessTesting == true)

        store2.resetToDefaults()
        #expect(store2.settings == ShelfSettings())
    }

    @Test("QA P0: autoDismissEmptyShelf == false preserves emptyShakeGraceDuration instead of encoding 0.0")
    func autoDismissEmptyShelfFalsePreservesGraceDuration() {
        var settings = ShelfSettings()
        settings.autoDismissEmptyShelf = false
        settings.emptyShelfDismissDelay = 4.5

        let cfg = settings.makeShelfConfiguration(isHeadlessTesting: true)
        #expect(cfg.autoDismissEmptyShelf == false)
        #expect(cfg.emptyShakeGraceDuration == 4.5)
    }

    @Test("ShelfHistoryStore deduplicates recent shelves, caps recent count, preserves pinned shelves, and persists JSON")
    func historyStorePersistenceDedupAndPinnedRetention() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storageURL = tempDir.appendingPathComponent("history.json")
        let history1 = ShelfHistoryStore(storageURL: storageURL, maxRecentCount: 3)

        func makeSnapshot(text: String, isPinned: Bool = false, color: ShelfColor = .neutral) -> ShelfSnapshot {
            let itemSnap = ShelfItemSnapshot(kind: .text, plainText: text)
            return ShelfSnapshot(title: text, color: color, isPinned: isPinned, items: [itemSnap])
        }

        let s1 = makeSnapshot(text: "First")
        let s2 = makeSnapshot(text: "Second")
        let s2Duplicate = makeSnapshot(text: "Second") // same contentSignature, different ShelfID
        let s3 = makeSnapshot(text: "Third")
        let s4 = makeSnapshot(text: "Fourth")

        history1.recordClosedShelf(s1)
        history1.recordClosedShelf(s2)
        history1.recordClosedShelf(s2Duplicate)
        #expect(history1.recentShelves.count == 2)
        #expect(history1.latestRecentShelf()?.title == "Second")

        history1.recordClosedShelf(s3)
        history1.recordClosedShelf(s4)
        // Capped at maxRecentCount = 3 -> newest first: Fourth, Third, Second (First evicted)
        #expect(history1.recentShelves.map(\.title) == ["Fourth", "Third", "Second"])

        // Pinned shelf survives recent cap and clearRecentShelves()
        let pinned = makeSnapshot(text: "Pinned Deck", isPinned: true, color: .green)
        history1.upsertPinnedShelf(pinned)
        #expect(history1.pinnedShelves.count == 1)

        // Reload from JSON on disk
        let history2 = ShelfHistoryStore(storageURL: storageURL, maxRecentCount: 3)
        #expect(history2.recentShelves.map(\.title) == ["Fourth", "Third", "Second"])
        #expect(history2.pinnedShelves.map(\.title) == ["Pinned Deck"])
        #expect(history2.pinnedShelves.first?.color == .green)

        history2.clearRecentShelves()
        #expect(history2.recentShelves.isEmpty)
        #expect(history2.pinnedShelves.count == 1)

        history2.removePinnedShelf(id: pinned.id)
        #expect(history2.pinnedShelves.isEmpty)
    }

    @Test("ShelfItemSnapshot caps embedded PNG > 4 MB and resolves renamed files via macOS bookmark")
    func snapshotImageCapAndBookmarkRenameResilience() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Oversized image (> 4 MB) is omitted from snapshot JSON to keep history fast & lean
        let hugePNG = Data(repeating: 0xFF, count: ShelfItemSnapshot.maxEmbeddedImageBytes + 1024)
        let hugeSnap = ShelfItemSnapshot(
            kind: .image,
            displayName: "Huge.png",
            pngData: hugePNG,
            pixelWidth: 4000,
            pixelHeight: 3000
        )
        #expect(hugeSnap.pngData == nil)

        // Create file -> snapshot (captures macOS URL bookmark) -> rename file on disk -> restore resolves new path!
        let originalURL = tempDir.appendingPathComponent("OriginalName.txt")
        let renamedURL = tempDir.appendingPathComponent("RenamedAfterClose.txt")
        try Data("Bookmark resilient content".utf8).write(to: originalURL)

        let item = ShelfItem(payload: .file(PasteboardCodec.makeFilePayload(url: originalURL)))
        let itemSnap = ShelfItemSnapshot(item: item, includeBookmarks: true)
        #expect(itemSnap.bookmarkData != nil)

        try FileManager.default.moveItem(at: originalURL, to: renamedURL)
        #expect(!FileManager.default.fileExists(atPath: originalURL.path))

        let restored = itemSnap.restorePayload()
        guard case .file(let restoredFile) = restored else {
            Issue.record("Expected bookmark-backed file restoration to succeed after rename")
            return
        }
        #expect(FilePayload.canonicalDedupPath(for: restoredFile.url) == FilePayload.canonicalDedupPath(for: renamedURL))
        #expect(restoredFile.displayName == "RenamedAfterClose.txt")
    }
}
