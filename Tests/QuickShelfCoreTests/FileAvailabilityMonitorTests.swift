import Foundation
import Testing
@testable import QuickShelfCore

@Suite("FileAvailabilityMonitor Tests")
@MainActor
struct FileAvailabilityMonitorTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfFileMonitorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("P0-13: Detects external file deletion within 500ms and updates ShelfStore availability")
    func detectsExternalFileDeletionWithin500ms() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("watched-document.txt")
        try Data("External deletion test".utf8).write(to: fileURL)

        let store = ShelfStore(spawnReason: .manual)
        let added = store.append(payloads: [.file(PasteboardCodec.makeFilePayload(url: fileURL))])
        #expect(added.count == 1)

        let monitor = FileAvailabilityMonitor(debounceInterval: 0.05)
        defer { monitor.stopAll() }

        var notifiedDirectories: [String] = []
        monitor.onDirectoryChanged = { dirPath in
            notifiedDirectories.append(dirPath)
            _ = store.revalidateFiles()
        }

        monitor.updateWatchedFileURLs([fileURL])
        #expect(monitor.activeFileDescriptorCount == 1)

        // Delete file externally
        try FileManager.default.removeItem(at: fileURL)

        // Wait up to 500ms for debounced kqueue DispatchSource notification
        let deadline = Date().addingTimeInterval(0.5)
        while notifiedDirectories.isEmpty && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        #expect(!notifiedDirectories.isEmpty, "Expected FileAvailabilityMonitor to report external deletion within 500ms")
        if case .missing = store.items[0].availability {
            // expected
        } else {
            Issue.record("Expected shelf item to be marked .missing after external deletion")
        }
    }

    @Test("P0-13: Deduplicates same-directory files, caps 100 files across 50 directories at <= 32 FDs, and releases to 0 on stopAll")
    func capsFileDescriptorsAt32AndReleasesCleanly() throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var urls: [URL] = []
        urls.reserveCapacity(100)

        for dirIndex in 0..<50 {
            let subDir = tempRoot.appendingPathComponent("dir-\(dirIndex)", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            for fileIndex in 0..<2 {
                let fileURL = subDir.appendingPathComponent("file-\(fileIndex).txt")
                try Data("x".utf8).write(to: fileURL)
                urls.append(fileURL)
            }
        }
        #expect(urls.count == 100)

        let monitor = FileAvailabilityMonitor()
        // Same directory deduplication: 2 files in dir-0 -> 1 FD
        monitor.updateWatchedFileURLs([urls[0], urls[1]])
        #expect(monitor.activeFileDescriptorCount == 1)

        // 100 files across 50 distinct directories -> strictly capped at <= 32 FDs
        monitor.updateWatchedFileURLs(urls)
        #expect(monitor.activeFileDescriptorCount == FileAvailabilityMonitor.maxWatchedDirectories)
        #expect(monitor.activeFileDescriptorCount <= 32)

        // Shrinking watched set drops unused FDs immediately
        monitor.updateWatchedFileURLs([urls[0], urls[2]])
        #expect(monitor.activeFileDescriptorCount == 2)

        // stopAll releases all FDs to 0
        monitor.stopAll()
        #expect(monitor.activeFileDescriptorCount == 0)
    }
}
