import AppKit
import Foundation
import Testing
@testable import QuickShelfCore

private final class SendableReaderBox: @unchecked Sendable {
    let call: (URL, (any Error)?) -> Void
    init(_ call: @escaping (URL, (any Error)?) -> Void) {
        self.call = call
    }
}

private final class SyntheticFilePromiseReceiver: NSFilePromiseReceiver, @unchecked Sendable {
    private let syntheticFileName: String
    private let syntheticData: Data
    private let syntheticError: Error?

    init(fileName: String, data: Data, error: Error? = nil) {
        self.syntheticFileName = fileName
        self.syntheticData = data
        self.syntheticError = error
        super.init()
    }

    required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
        return nil
    }

    override var fileNames: [String] {
        [syntheticFileName]
    }

    override func receivePromisedFiles(
        atDestination destinationDir: URL,
        options: [AnyHashable: Any] = [:],
        operationQueue: OperationQueue,
        reader: @escaping (URL, (any Error)?) -> Void
    ) {
        let name = syntheticFileName
        let data = syntheticData
        let error = syntheticError
        let readerBox = SendableReaderBox(reader)
        operationQueue.addOperation {
            if let error {
                readerBox.call(destinationDir.appendingPathComponent(name), error)
                return
            }
            let safeName = PasteboardCodec.sanitizeFileName(name, defaultBase: "Promised", requiredExtension: "png")
            let targetURL = destinationDir.appendingPathComponent(safeName)
            do {
                try data.write(to: targetURL, options: .atomic)
                readerBox.call(targetURL, nil)
            } catch {
                readerBox.call(targetURL, error)
            }
        }
    }
}

private final class EscapingPathPromiseReceiver: NSFilePromiseReceiver, @unchecked Sendable {
    private let escapedURL: URL
    private let createSymlinkInsideSession: Bool

    init(escapedURL: URL, createSymlinkInsideSession: Bool = false) {
        self.escapedURL = escapedURL
        self.createSymlinkInsideSession = createSymlinkInsideSession
        super.init()
    }

    required init?(pasteboardPropertyList propertyList: Any, ofType type: NSPasteboard.PasteboardType) {
        return nil
    }

    override var fileNames: [String] {
        ["evil.txt"]
    }

    override func receivePromisedFiles(
        atDestination destinationDir: URL,
        options: [AnyHashable: Any] = [:],
        operationQueue: OperationQueue,
        reader: @escaping (URL, (any Error)?) -> Void
    ) {
        let escaped = escapedURL
        let useSymlink = createSymlinkInsideSession
        let readerBox = SendableReaderBox(reader)
        operationQueue.addOperation {
            if useSymlink {
                let linkURL = destinationDir.appendingPathComponent("escape-link.txt")
                try? FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: escaped)
                readerBox.call(linkURL, nil)
            } else {
                readerBox.call(escaped, nil)
            }
        }
    }
}

@Suite("DragPayloadBuilder & Integrity Tests")
@MainActor
struct DragPayloadIntegrityTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfDragIntegrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 16, height: Int = 16) -> Data {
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
        NSColor.systemGreen.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    @Test("Produces strictly 1 writer per ShelfItem with no phantom extra items")
    func oneWriterPerItemAndRoundTrip() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("Tài liệu thử nghiệm #1 %20 'trích dẫn'.txt")
        let fileData = Data("Original file content".utf8)
        try fileData.write(to: fileURL)

        let pngData = makeSamplePNGData()
        let shelfID = UUID()

        let items = [
            ShelfItem(payload: .file(FilePayload(url: fileURL, displayName: fileURL.lastPathComponent, isDirectory: false, fileSizeBytes: Int64(fileData.count)))),
            ShelfItem(payload: .url(URLPayload(url: URL(string: "https://swift.org")!, title: "Swift.org"))),
            ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 16, pixelHeight: 16, suggestedFileName: "Sample.png"))),
            ShelfItem(payload: .text(TextPayload(plainText: "Đoạn văn bản giữ tạm")))
        ]

        let prep = DragPayloadBuilder.prepareDragOut(items: items, sourceShelfID: shelfID)
        guard case .ready(let writers, let itemIDs) = prep else {
            Issue.record("Expected .ready drag-out preparation result")
            return
        }

        #expect(writers.count == 4)
        #expect(itemIDs == items.map(\.id))

        // Verify individual round-trip for each content type via isolated NSPasteboard
        for (idx, writer) in writers.enumerated() {
            let pb = NSPasteboard.withUniqueName()
            defer { pb.releaseGlobally() }
            pb.clearContents()
            let wrote = pb.writeObjects([writer])
            #expect(wrote)

            let decoded = PasteboardCodec.readPayloads(from: pb)
            #expect(decoded.count == 1)

            switch idx {
            case 0:
                if case .file(let f) = decoded[0] {
                    #expect(f.url.path == fileURL.path)
                } else {
                    Issue.record("Expected .file round-trip")
                }
            case 1:
                #expect(decoded[0] == .url(URLPayload(url: URL(string: "https://swift.org")!, title: "Swift.org")))
                #expect(PasteboardCodec.readSourceShelfID(from: pb) == shelfID)
            case 2:
                if case .image(let img) = decoded[0] {
                    #expect(img.pngData == pngData)
                } else {
                    Issue.record("Expected .image round-trip")
                }
                #expect(PasteboardCodec.readSourceShelfID(from: pb) == shelfID)
            case 3:
                #expect(decoded[0] == .text(TextPayload(plainText: "Đoạn văn bản giữ tạm")))
                #expect(PasteboardCodec.readSourceShelfID(from: pb) == shelfID)
            default:
                break
            }
        }
    }

    @Test("P0-02: Writing all 4 mixed writers onto ONE pasteboard decodes all 4 payloads in exact order")
    func combinedMixedMultiTypePasteboardRoundTrip() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("MixedReport.txt")
        try Data("Mixed content".utf8).write(to: fileURL)
        let pngData = makeSamplePNGData(width: 24, height: 24)
        let shelfID = UUID()

        let items = [
            ShelfItem(payload: .file(FilePayload(url: fileURL, displayName: "MixedReport.txt", isDirectory: false, fileSizeBytes: 13))),
            ShelfItem(payload: .url(URLPayload(url: URL(string: "https://developer.apple.com")!, title: "Apple Dev"))),
            ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 24, pixelHeight: 24, suggestedFileName: "Diagram.png"))),
            ShelfItem(payload: .text(TextPayload(plainText: "Ghi chú nhanh")))
        ]

        let prep = DragPayloadBuilder.prepareDragOut(
            items: items,
            sourceShelfID: shelfID,
            materializeVirtualFilesDirectory: tempDir
        )
        guard case .ready(let writers, _) = prep else {
            Issue.record("Expected .ready result")
            return
        }
        #expect(writers.count == 4)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        #expect(pb.writeObjects(writers))

        let decoded = PasteboardCodec.readPayloads(from: pb)
        #expect(decoded.count == 4)
        guard decoded.count == 4 else { return }

        if case .file(let f) = decoded[0] {
            #expect(FilePayload.canonicalDedupPath(for: f.url) == FilePayload.canonicalDedupPath(for: fileURL))
        } else {
            Issue.record("Expected item 0 to be .file")
        }
        #expect(decoded[1] == .url(URLPayload(url: URL(string: "https://developer.apple.com")!, title: "Apple Dev")))
        if case .image(let img) = decoded[2] {
            #expect(img.pngData == pngData)
        } else {
            Issue.record("Expected item 2 to be .image (even with materialized temp .fileURL)")
        }
        #expect(decoded[3] == .text(TextPayload(plainText: "Ghi chú nhanh")))
    }

    @Test("Detects missing source file before drag-out without crashing")
    func missingFileBeforeDragOutReturnsMissingFiles() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("đã bị xoá.txt")
        let item = ShelfItem(payload: .file(FilePayload(url: missingURL, displayName: missingURL.lastPathComponent, isDirectory: false, fileSizeBytes: 12)))

        let result = DragPayloadBuilder.prepareDragOut(items: [item], sourceShelfID: UUID())
        guard case .missingFiles(let ids, let urls) = result else {
            Issue.record("Expected .missingFiles when file does not exist")
            return
        }
        #expect(ids == [item.id])
        #expect(urls.map(\.path) == [missingURL.path])
    }

    @Test("P0-13: Broken/dangling symlink does NOT falsely abort drag-out as .missingFiles")
    func brokenSymlinkDoesNotFailAsMissingFile() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("deleted-target.txt")
        let symlinkURL = tempDir.appendingPathComponent("dangling-link.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetURL)
        #expect(!FileManager.default.fileExists(atPath: symlinkURL.path))

        let item = ShelfItem(payload: .file(FilePayload(url: symlinkURL, displayName: "dangling-link.txt", isDirectory: false, fileSizeBytes: nil)))
        let result = DragPayloadBuilder.prepareDragOut(items: [item], sourceShelfID: UUID())
        guard case .ready(let writers, let ids) = result else {
            Issue.record("Expected broken symlink to prepare as .ready rather than .missingFiles")
            return
        }
        #expect(writers.count == 1)
        #expect(ids == [item.id])
    }

    @Test("QuickShelfImagePromiseProvider exposes PNG, TIFF, sourceShelfID, runs off-main, and sanitizes hostile names")
    func imagePromiseProviderWritesFileAndPasteboardTypes() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngData = makeSamplePNGData(width: 20, height: 14)
        let shelfID = UUID()
        let item = ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 20, pixelHeight: 14, suggestedFileName: "Ảnh thử nghiệm.png")))

        let prep = DragPayloadBuilder.prepareDragOut(
            items: [item],
            sourceShelfID: shelfID,
            materializeVirtualFilesDirectory: tempDir
        )
        guard case .ready(let writers, _) = prep,
              let provider = writers.first as? QuickShelfImagePromiseProvider else {
            Issue.record("Expected QuickShelfImagePromiseProvider")
            return
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let types = provider.writableTypes(for: pb)
        #expect(types.contains(.png))
        #expect(types.contains(.tiff))
        #expect(types.contains(.fileURL))
        #expect(types.contains(PasteboardReadOptions.internalSourceShelfType))

        #expect((provider.pasteboardPropertyList(forType: .png) as? Data) == pngData)
        #expect((provider.pasteboardPropertyList(forType: .tiff) as? Data) != nil)
        #expect((provider.pasteboardPropertyList(forType: PasteboardReadOptions.internalSourceShelfType) as? String) == shelfID.uuidString)

        let materializedStr = try #require(provider.pasteboardPropertyList(forType: .fileURL) as? String)
        let materializedURL = try #require(URL(string: materializedStr))
        #expect(try Data(contentsOf: materializedURL) == pngData)

        let delegate = try #require(provider.delegate)
        let promiseQueue = try #require(delegate.operationQueue?(for: provider))
        #expect(promiseQueue !== OperationQueue.main)

        let promisedName = delegate.filePromiseProvider(provider, fileNameForType: provider.fileType)
        #expect(promisedName == "Ảnh thử nghiệm.png")

        let destURL = tempDir.appendingPathComponent(promisedName)
        let capturedError: (any Error)? = await withCheckedContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: destURL) { err in
                continuation.resume(returning: err)
            }
        }
        #expect(capturedError == nil)
        #expect(try Data(contentsOf: destURL) == pngData)

        // Hostile filename sanitization in provider + delegate
        let hostileName = "../../etc/passwd:evil.png"
        let hostileItem = ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 20, pixelHeight: 14, suggestedFileName: hostileName)))
        let hostilePrep = DragPayloadBuilder.prepareDragOut(items: [hostileItem], sourceShelfID: shelfID)
        guard case .ready(let hostileWriters, _) = hostilePrep,
              let hostileProvider = hostileWriters.first as? QuickShelfImagePromiseProvider else {
            Issue.record("Expected hostile QuickShelfImagePromiseProvider")
            return
        }
        let safePromised = try #require(hostileProvider.delegate).filePromiseProvider(hostileProvider, fileNameForType: hostileProvider.fileType)
        #expect(!safePromised.contains("/"))
        #expect(!safePromised.contains(":"))
        #expect(!safePromised.contains(".."))
        #expect(safePromised.hasSuffix(".png"))

        let hostileDest = tempDir.appendingPathComponent(safePromised)
        let hostileErr: (any Error)? = await withCheckedContinuation { continuation in
            hostileProvider.delegate?.filePromiseProvider(hostileProvider, writePromiseTo: hostileDest) { err in
                continuation.resume(returning: err)
            }
        }
        #expect(hostileErr == nil)
        #expect(try Data(contentsOf: hostileDest) == pngData)
    }

    @Test("P0-04: TempDragFileCache materializes image/text/webloc with delayed GC and safe scoped sweep")
    func tempDragFileCacheLifecycleAndDelayedGC() async throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let cache = TempDragFileCache(baseDirectory: tempRoot, retentionInterval: 600)
        let pngData = makeSamplePNGData(width: 12, height: 12)

        let imgURL = try await cache.materializeImage(pngData: pngData, suggestedFileName: "../../bad:img")
        #expect(FileManager.default.fileExists(atPath: imgURL.path))
        #expect(imgURL.pathExtension == "png")
        #expect(try Data(contentsOf: imgURL) == pngData)

        let txtURL = try await cache.materializeText(plainText: "Xin chào", rtfData: nil, suggestedFileName: "note")
        #expect(FileManager.default.fileExists(atPath: txtURL.path))
        #expect(txtURL.pathExtension == "txt")
        #expect(try String(contentsOf: txtURL, encoding: .utf8) == "Xin chào")

        let weblocURL = try await cache.materializeWebloc(url: URL(string: "https://apple.com")!, title: "Apple")
        #expect(FileManager.default.fileExists(atPath: weblocURL.path))
        #expect(weblocURL.pathExtension == "webloc")

        // Sweep at current time MUST NOT prematurely delete active files
        await cache.sweepExpired(now: Date())
        #expect(FileManager.default.fileExists(atPath: imgURL.path))
        #expect(FileManager.default.fileExists(atPath: txtURL.path))
        #expect(FileManager.default.fileExists(atPath: weblocURL.path))

        // Sweep after retention window expires MUST clean up expired session directories
        await cache.sweepExpired(now: Date().addingTimeInterval(601))
        #expect(!FileManager.default.fileExists(atPath: imgURL.path))
        #expect(!FileManager.default.fileExists(atPath: txtURL.path))
        #expect(!FileManager.default.fileExists(atPath: weblocURL.path))
    }

    @Test("P0-03: FilePromiseCache receives promised files off-main, marks temp-managed, and sweeps expired dirs")
    func filePromiseCacheRoundTrip() async throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let pngData = makeSamplePNGData(width: 18, height: 18)
        let item = ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 18, pixelHeight: 18, suggestedFileName: "PromisedShot.png")))
        let prep = DragPayloadBuilder.prepareDragOut(items: [item], sourceShelfID: UUID())
        guard case .ready(let writers, _) = prep else {
            Issue.record("Expected ready writers")
            return
        }

        // Verify pasteboard registers readable NSFilePromiseReceiver objects from QuickShelfImagePromiseProvider
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        pb.clearContents()
        #expect(pb.writeObjects(writers))
        let pasteboardReceivers = (pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []
        #expect(pasteboardReceivers.count == 1)

        // Drive FilePromiseCache.receivePromises off-main via synthetic NSFilePromiseReceiver
        // (AppKit forbids invoking real NSFilePromiseReceiver.receivePromisedFiles outside a live CoreDrag performDragOperation)
        let promiseCache = FilePromiseCache(baseDirectory: tempRoot)
        #expect(promiseCache.operationQueue !== OperationQueue.main)
        #expect(promiseCache.operationQueue.maxConcurrentOperationCount == 1)

        let syntheticReceiver = SyntheticFilePromiseReceiver(fileName: "PromisedShot.png", data: pngData)
        let receivedPayloads: [FilePayload] = await withCheckedContinuation { continuation in
            var collected: [FilePayload] = []
            promiseCache.receivePromises(
                [syntheticReceiver],
                onFileReceived: { result in
                    if case .success(let payload) = result {
                        collected.append(payload)
                    }
                },
                onAllCompleted: {
                    continuation.resume(returning: collected)
                }
            )
        }

        #expect(receivedPayloads.count == 1)
        let first = try #require(receivedPayloads.first)
        #expect(first.isTemporaryManaged == true)
        #expect(FileManager.default.fileExists(atPath: first.url.path))
        #expect(try Data(contentsOf: first.url) == pngData)

        // Sweep with huge threshold keeps fresh session; sweep with 0 cleans it up
        promiseCache.sweepExpired(olderThan: 3600)
        #expect(FileManager.default.fileExists(atPath: first.url.path))
        promiseCache.sweepExpired(olderThan: 0)
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
    }

    @Test("QA P1 / P0-03: FilePromiseCache rejects promised paths or symlinks escaping drop session directory")
    func filePromiseCacheRejectsPathTraversalAndSymlinkEscape() async throws {
        let tempRoot = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let outsideDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }

        let outsideSecretFile = outsideDir.appendingPathComponent("user-secret.txt")
        try Data("Do not touch or claim as temp-managed".utf8).write(to: outsideSecretFile)

        let promiseCache = FilePromiseCache(baseDirectory: tempRoot)

        // 1. Direct outside existing path MUST be rejected
        let directEscapeReceiver = EscapingPathPromiseReceiver(escapedURL: outsideSecretFile, createSymlinkInsideSession: false)
        let directResults: [Result<FilePayload, Error>] = await withCheckedContinuation { continuation in
            var results: [Result<FilePayload, Error>] = []
            promiseCache.receivePromises(
                [directEscapeReceiver],
                onFileReceived: { results.append($0) },
                onAllCompleted: { continuation.resume(returning: results) }
            )
        }
        #expect(directResults.count == 1)
        if case .success = directResults[0] {
            Issue.record("Expected FilePromiseCache to reject existing file outside session directory")
        }

        // 2. Symlink placed inside session directory pointing outside MUST also be rejected
        let symlinkEscapeReceiver = EscapingPathPromiseReceiver(escapedURL: outsideSecretFile, createSymlinkInsideSession: true)
        let symlinkResults: [Result<FilePayload, Error>] = await withCheckedContinuation { continuation in
            var results: [Result<FilePayload, Error>] = []
            promiseCache.receivePromises(
                [symlinkEscapeReceiver],
                onFileReceived: { results.append($0) },
                onAllCompleted: { continuation.resume(returning: results) }
            )
        }
        #expect(symlinkResults.count == 1)
        if case .success = symlinkResults[0] {
            Issue.record("Expected FilePromiseCache to reject symlink escaping session directory")
        }

        // Outside user file remains completely untouched even after sweeping promiseCache
        promiseCache.sweepExpired(olderThan: 0)
        #expect(FileManager.default.fileExists(atPath: outsideSecretFile.path))
    }
}
