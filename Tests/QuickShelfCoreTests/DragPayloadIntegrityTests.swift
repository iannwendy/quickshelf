import AppKit
import Foundation
import Testing
@testable import QuickShelfCore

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

    @Test("QuickShelfImagePromiseProvider exposes PNG, TIFF, sourceShelfID, and writes valid promised file")
    func imagePromiseProviderWritesFileAndPasteboardTypes() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngData = makeSamplePNGData(width: 20, height: 14)
        let shelfID = UUID()
        let item = ShelfItem(payload: .image(ImagePayload(pngData: pngData, pixelWidth: 20, pixelHeight: 14, suggestedFileName: "Ảnh thử nghiệm.png")))

        let prep = DragPayloadBuilder.prepareDragOut(items: [item], sourceShelfID: shelfID)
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
        #expect(types.contains(PasteboardReadOptions.internalSourceShelfType))

        #expect((provider.pasteboardPropertyList(forType: .png) as? Data) == pngData)
        #expect((provider.pasteboardPropertyList(forType: .tiff) as? Data) != nil)
        #expect((provider.pasteboardPropertyList(forType: PasteboardReadOptions.internalSourceShelfType) as? String) == shelfID.uuidString)

        let delegate = try #require(provider.delegate)
        #expect(delegate.operationQueue?(for: provider) === OperationQueue.main)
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
    }
}
