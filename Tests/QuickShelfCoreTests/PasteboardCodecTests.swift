import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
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

    private func makeSampleBitmap(width: Int = 24, height: Int = 18) -> NSBitmapImageRep {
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
        return rep
    }

    private func makeSamplePNGData(width: Int = 24, height: Int = 18) -> Data {
        makeSampleBitmap(width: width, height: height).representation(using: .png, properties: [:])!
    }

    private func makeEncodedImageData(utType: UTType, width: Int = 20, height: Int = 16) -> Data? {
        guard let cgImage = makeSampleBitmap(width: width, height: height).cgImage else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            utType.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest), mutableData.length > 0 else {
            return nil
        }
        return mutableData as Data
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

    @Test("P0-01: Resolves Finder fileReferenceURL and deduplicates against NFD NSFilenamesPboardType without phantom /.file/id=")
    func resolvesFileReferenceURLAndDeduplicatesNFD() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let vietnameseName = "Báo cáo quý 4 — Tiếng Việt.txt".precomposedStringWithCanonicalMapping
        let fileURL = tempDir.appendingPathComponent(vietnameseName)
        try Data("Finder file reference payload".utf8).write(to: fileURL)

        let cfFileRef = try #require(CFURLCreateFileReferenceURL(nil, fileURL as CFURL, nil)?.takeRetainedValue())
        let fileRefString = CFURLGetString(cfFileRef) as String
        #expect(fileRefString.contains("/.file/id="))

        try withUniquePasteboard { pb in
            pb.clearContents()
            let item1 = NSPasteboardItem()
            item1.setString(fileRefString, forType: .fileURL)

            let nfdPath = fileURL.path.decomposedStringWithCanonicalMapping
            let nfdURL = URL(fileURLWithPath: nfdPath)
            let item2 = NSPasteboardItem()
            item2.setString(nfdURL.absoluteString, forType: .fileURL)

            pb.writeObjects([item1, item2])
            // Also attach legacy pasteboard-level NSFilenamesPboardType with NFD path
            pb.setPropertyList([nfdPath], forType: NSPasteboard.PasteboardType("NSFilenamesPboardType"))

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .file(let decoded) = payloads[0] else {
                Issue.record("Expected single .file payload")
                return
            }
            #expect(!decoded.url.path.contains("/.file/id="))
            #expect(FilePayload.canonicalDedupPath(for: decoded.url) == FilePayload.canonicalDedupPath(for: fileURL))
            #expect(FileManager.default.fileExists(atPath: decoded.url.path))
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

    @Test("P0-02/P0-03: Image data beats .URL on browser <img> drags carrying both PNG/JPEG and src URL")
    func imageWinsOverURLOnBrowserImageDrag() throws {
        let pngData = makeSamplePNGData(width: 40, height: 30)
        try withUniquePasteboard { pb in
            pb.clearContents()
            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            item.setString("https://cdn.example.com/hero.png", forType: .URL)
            item.setString("Hero Banner", forType: NSPasteboard.PasteboardType("public.url-name"))
            pb.writeObjects([item])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 1)
            guard case .image(let img) = payloads[0] else {
                Issue.record("Expected .image to win over .url for browser <img> drag")
                return
            }
            #expect(img.pixelWidth == 40)
            #expect(img.pixelHeight == 30)
            #expect(img.suggestedFileName == "Hero Banner.png")
        }

        if let jpegData = makeEncodedImageData(utType: .jpeg, width: 28, height: 22) {
            try withUniquePasteboard { pb in
                pb.clearContents()
                let item = NSPasteboardItem()
                item.setData(jpegData, forType: NSPasteboard.PasteboardType("public.jpeg"))
                item.setString("https://cdn.example.com/photo.jpg", forType: .URL)
                pb.writeObjects([item])

                let payloads = PasteboardCodec.readPayloads(from: pb)
                #expect(payloads.count == 1)
                guard case .image(let img) = payloads[0] else {
                    Issue.record("Expected JPEG .image to win over .url")
                    return
                }
                #expect(img.pixelWidth == 28)
                #expect(img.pixelHeight == 22)
            }
        }
    }

    @Test("P2-03: Mixed pasteboard with PNG, JPEG, and GIF decodes every image item via ImageIO")
    func decodesMixedImageFormatsPerItem() throws {
        let pngData = makeSamplePNGData(width: 16, height: 12)
        let jpegData = try #require(makeEncodedImageData(utType: .jpeg, width: 20, height: 14))
        let gifData = try #require(makeEncodedImageData(utType: .gif, width: 24, height: 18))

        try withUniquePasteboard { pb in
            pb.clearContents()
            let i1 = NSPasteboardItem()
            i1.setData(pngData, forType: .png)
            let i2 = NSPasteboardItem()
            i2.setData(jpegData, forType: NSPasteboard.PasteboardType("public.jpeg"))
            let i3 = NSPasteboardItem()
            i3.setData(gifData, forType: NSPasteboard.PasteboardType("com.compuserve.gif"))
            pb.writeObjects([i1, i2, i3])

            let payloads = PasteboardCodec.readPayloads(from: pb)
            #expect(payloads.count == 3)
            for payload in payloads {
                guard case .image(let img) = payload else {
                    Issue.record("Expected .image for all 3 formats")
                    return
                }
                #expect(!img.pngData.isEmpty)
            }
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

    @Test("P2-01 & P2-02: Rejects whitespace-only text and dangerous javascript:/about:blank URLs")
    func rejectsWhitespaceAndDangerousURLSchemes() throws {
        try withUniquePasteboard { pb in
            pb.clearContents()
            pb.setString("   \n\t   \r\n ", forType: .string)
            #expect(PasteboardCodec.readPayloads(from: pb).isEmpty)
            #expect(PasteboardCodec.hasSupportedContent(on: pb) == false)
        }

        try withUniquePasteboard { pb in
            pb.clearContents()
            let jsItem = NSPasteboardItem()
            jsItem.setString("javascript:alert(1)", forType: .URL)
            let aboutItem = NSPasteboardItem()
            aboutItem.setString("about:blank", forType: .URL)
            let jsText = NSPasteboardItem()
            jsText.setString("javascript:void(0)", forType: .string)
            pb.writeObjects([jsItem, aboutItem, jsText])

            #expect(PasteboardCodec.readPayloads(from: pb).isEmpty)
            #expect(PasteboardCodec.hasSupportedContent(on: pb) == false)
        }
    }

    @Test("P1-13: Classifies macOS packages (.app/.rtfd) and offloaded .icloud placeholders accurately")
    func detectsPackagesAndICloudPlaceholders() throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let appBundle = tempDir.appendingPathComponent("SampleTool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appBundle, withIntermediateDirectories: true)

        let rtfdPackage = tempDir.appendingPathComponent("Notes.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdPackage, withIntermediateDirectories: true)

        let icloudStub = tempDir.appendingPathComponent(".Proposal.pdf.icloud")
        try Data("stub".utf8).write(to: icloudStub)

        let appPayload = PasteboardCodec.makeFilePayload(url: appBundle)
        #expect(appPayload.isPackage == true)
        #expect(ShelfItem(payload: .file(appPayload)).subtitle == "App")

        let rtfdPayload = PasteboardCodec.makeFilePayload(url: rtfdPackage)
        #expect(rtfdPayload.isPackage == true)
        #expect(ShelfItem(payload: .file(rtfdPayload)).subtitle != "Folder")

        let icloudPayload = PasteboardCodec.makeFilePayload(url: icloudStub)
        #expect(icloudPayload.isICloudPlaceholder == true)
        #expect(ShelfItem(payload: .file(icloudPayload)).subtitle == "Not downloaded from iCloud")
    }

    @Test("P0-04: sanitizeFileName neutralizes path traversal, illegal chars, leading dots, and caps UTF-8 bytes <= 200")
    func sanitizesHostileAndLongFilenames() {
        let traversal = PasteboardCodec.sanitizeFileName("../../a/b:c.png", defaultBase: "Image", requiredExtension: "png")
        #expect(!traversal.contains("/"))
        #expect(!traversal.contains(":"))
        #expect(!traversal.contains(".."))
        #expect(!traversal.hasPrefix("."))
        #expect(traversal.hasSuffix(".png"))

        let hidden = PasteboardCodec.sanitizeFileName(".secret\u{0000}name", defaultBase: "Item", requiredExtension: "txt")
        #expect(!hidden.hasPrefix("."))
        #expect(!hidden.contains("\0"))
        #expect(hidden.hasSuffix(".txt"))

        let empty = PasteboardCodec.sanitizeFileName("///:::...", defaultBase: "Image", requiredExtension: "png")
        #expect(empty == "Image.png")

        let longVietnamese = String(repeating: "Tài liệu thử nghiệm tiếng Việt ", count: 15) + ".png"
        let capped = PasteboardCodec.sanitizeFileName(longVietnamese, defaultBase: "Image", requiredExtension: "png")
        #expect(capped.utf8.count <= 200)
        #expect(capped.hasSuffix(".png"))
        #expect(!capped.isEmpty)

        // Benign Vietnamese filename remains intact
        let benign = PasteboardCodec.sanitizeFileName("Ảnh thử nghiệm.png", defaultBase: "Image", requiredExtension: "png")
        #expect(benign == "Ảnh thử nghiệm.png")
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
            #expect(PasteboardCodec.hasSupportedContent(on: pb) == true)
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
            #expect(PasteboardCodec.hasSupportedContent(on: pb) == true)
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
