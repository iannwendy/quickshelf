import AppKit
import Foundation
import Testing
@testable import QuickShelfCore

@Suite("PasteboardCodec Tests")
@MainActor
struct PasteboardCodecTests {
    private func withUniquePasteboard(_ body: (NSPasteboard) throws -> Void) throws {
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        try body(pb)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuickShelfCodecTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSamplePNGData(width: Int = 24, height: Int = 18) -> Data {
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
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    @Test("Decodes files, nested directories, symlinks, and Vietnamese NFC/NFD special filenames")
    func readsFilesFoldersSymlinksAndVietnameseNames() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let nfcName = "Tài liệu thử nghiệm #1 %20 'trích dẫn'.txt".precomposedStringWithCanonicalMapping
        let nfdName = "Tài liệu bản sao #2 %20 'nfd'.txt".decomposedStringWithCanonicalMapping
        let nfcFile = tempDir.appendingPathComponent(nfcName)
        let nfdFile = tempDir.appendingPathComponent(nfdName)

        let payloadBytes = Data("Xin chào Việt Nam".utf8)
        try payloadBytes.write(to: nfcFile)
        try payloadBytes.write(to: nfdFile)

        let nestedDir = tempDir.appendingPathComponent("Thư mục con/Tầng 2", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let symlinkURL = tempDir.appendingPathComponent("liên-kết-mềm.txt")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: nfcFile)

        try withUniquePasteboard { pb in
            pb.clearContents()
            pb.writeObjects([nfcFile as NSURL, nfdFile as NSURL, nestedDir as NSURL, symlinkURL as NSURL])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 4)

            if case .file(let f0) = payloads[0] {
                #expect(f0.url.path == nfcFile.path)
                #expect(f0.displayName == nfcName)
                #expect(f0.isDirectory == false)
                #expect(f0.fileSizeBytes == Int64(payloadBytes.count))
            } else {
                Issue.record("Expected first payload to be .file")
            }

            if case .file(let f1) = payloads[1] {
                #expect(f1.url.path == nfdFile.path)
                #expect(f1.isDirectory == false)
            } else {
                Issue.record("Expected second payload to be .file")
            }

            if case .file(let f2) = payloads[2] {
                #expect(f2.isDirectory == true)
                #expect(f2.fileSizeBytes == nil)
            } else {
                Issue.record("Expected third payload to be .file directory")
            }

            if case .file(let f3) = payloads[3] {
                #expect(f3.url.path == symlinkURL.path)
                #expect(f3.displayName == "liên-kết-mềm.txt")
            } else {
                Issue.record("Expected fourth payload to be .file symlink")
            }
        }
    }

    @Test("File URL takes priority over thumbnail image on pasteboard")
    func fileURLWinsOverImageRepresentation() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngFile = tempDir.appendingPathComponent("ảnh chụp màn hình.png")
        let pngData = makeSamplePNGData()
        try pngData.write(to: pngFile)

        try withUniquePasteboard { pb in
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString(pngFile.absoluteString, forType: .fileURL)
            item.setData(pngData, forType: .png)
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .file(let filePayload) = payloads[0] else {
                Issue.record("Expected .file priority over .image")
                return
            }
            #expect(filePayload.url.path == pngFile.path)
        }
    }

    @Test("Decodes plain Vietnamese multiline text, RTF rich text, and promotes strict http/https URL text")
    func readsTextRTFAndPromotesStrictURL() throws {
        try withUniquePasteboard { pb in
            pb.clearContents()
            let text = "Dòng 1: Tiếng Việt có dấu\nDòng 2: giữ nguyên định dạng."
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads == [.text(TextPayload(plainText: text, rtfData: nil))])
        }

        // RTF rich text
        try withUniquePasteboard { pb in
            pb.clearContents()
            let attr = NSAttributedString(
                string: "Văn bản định dạng RTF",
                attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
            )
            let rtfData = try attr.data(
                from: NSRange(location: 0, length: attr.length),
                documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
            )
            let item = NSPasteboardItem()
            item.setData(rtfData, forType: .rtf)
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .text(let textPayload) = payloads[0] else {
                Issue.record("Expected .text payload for RTF")
                return
            }
            #expect(textPayload.plainText == "Văn bản định dạng RTF")
            #expect(textPayload.rtfData == rtfData)
        }

        // Strict single http/https URL string promotes to .url
        try withUniquePasteboard { pb in
            pb.clearContents()
            pb.setString("  https://developer.apple.com/documentation/appkit  ", forType: .string)

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads == [
                .url(URLPayload(url: URL(string: "https://developer.apple.com/documentation/appkit")!, title: nil))
            ])
        }

        // Text with whitespace around words + URL stays .text
        try withUniquePasteboard { pb in
            pb.clearContents()
            let sentence = "Xem tại https://example.com nhé"
            pb.setString(sentence, forType: .string)
            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads == [.text(TextPayload(plainText: sentence, rtfData: nil))])
        }
    }

    @Test("Decodes PNG, TIFF, and NSImage pasteboard payloads")
    func readsImagesFromPNGTIFFAndNSImage() throws {
        let pngData = makeSamplePNGData(width: 32, height: 20)

        try withUniquePasteboard { pb in
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            item.setString("Screenshot", forType: NSPasteboard.PasteboardType("public.url-name"))
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .image(let img) = payloads[0] else {
                Issue.record("Expected .image for PNG pasteboard item")
                return
            }
            #expect(img.pngData == pngData)
            #expect(img.pixelWidth == 32)
            #expect(img.pixelHeight == 20)
            #expect(img.suggestedFileName == "Screenshot.png")
        }

        // TIFF -> converted to valid PNG
        let tiffData = NSImage(data: pngData)!.tiffRepresentation!
        try withUniquePasteboard { pb in
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(tiffData, forType: .tiff)
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .image(let img) = payloads[0] else {
                Issue.record("Expected .image for TIFF pasteboard item")
                return
            }
            #expect(!img.pngData.isEmpty)
            #expect(NSBitmapImageRep(data: img.pngData) != nil)
        }
    }

    @Test("Decodes URLs with titles and WebURLsWithTitlesPboardType, plus source shelf ID")
    func readsURLsAndSourceShelfID() throws {
        let shelfID = UUID()
        try withUniquePasteboard { pb in
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setString("https://swift.org/testing", forType: .URL)
            item.setString("Swift Testing", forType: NSPasteboard.PasteboardType("public.url-name"))
            item.setString(shelfID.uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads == [
                .url(URLPayload(url: URL(string: "https://swift.org/testing")!, title: "Swift Testing"))
            ])
            #expect(PasteboardCodec.readSourceShelfID(from: pb) == shelfID)
        }

        try withUniquePasteboard { pb in
            pb.clearContents()
            let webType = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
            pb.setPropertyList(
                [["https://apple.com", "https://github.com"], ["Apple", "GitHub"]],
                forType: webType
            )
            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 2)
            #expect(payloads[0] == .url(URLPayload(url: URL(string: "https://apple.com")!, title: "Apple")))
            #expect(payloads[1] == .url(URLPayload(url: URL(string: "https://github.com")!, title: "GitHub")))
        }
    }
}
