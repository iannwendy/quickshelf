import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import QuickShelfCore

// MARK: - Test FileManager Spies & Fault Injectors

private final class TrashSpyFileManager: FileManager, @unchecked Sendable {
    let mockTrashDirectory: URL
    private let lock = NSLock()
    private(set) var trashedSources: [URL] = []
    private(set) var removeItemCallCount = 0

    init(mockTrashDirectory: URL) {
        self.mockTrashDirectory = mockTrashDirectory
        super.init()
    }

    override func trashItem(at url: URL, resultingItemURL outResultingURL: AutoreleasingUnsafeMutablePointer<NSURL?>?) throws {
        try FileManager.default.createDirectory(at: mockTrashDirectory, withIntermediateDirectories: true)
        let dest = mockTrashDirectory.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: dest)
        lock.lock()
        trashedSources.append(url)
        lock.unlock()
        outResultingURL?.pointee = dest as NSURL
    }

    override func removeItem(at URL: URL) throws {
        lock.lock()
        removeItemCallCount += 1
        lock.unlock()
        throw NSError(domain: "TrashSpyFileManager", code: 999, userInfo: [NSLocalizedDescriptionKey: "removeItem must never be called"])
    }

    override func removeItem(atPath path: String) throws {
        lock.lock()
        removeItemCallCount += 1
        lock.unlock()
        throw NSError(domain: "TrashSpyFileManager", code: 999, userInfo: [NSLocalizedDescriptionKey: "removeItem must never be called"])
    }
}

private final class FailingPhase2MoveFileManager: FileManager, @unchecked Sendable {
    private let lock = NSLock()
    private let failOnMoveNumber: Int
    private var moveAttempt = 0

    init(failOnMoveNumber: Int) {
        self.failOnMoveNumber = failOnMoveNumber
        super.init()
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        lock.lock()
        moveAttempt += 1
        let current = moveAttempt
        lock.unlock()

        if current == failOnMoveNumber {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: NSFileWriteNoPermissionError,
                userInfo: [NSLocalizedDescriptionKey: "Simulated disk error on move #\(current)"]
            )
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

// MARK: - Quick Actions Test Suite

@Suite("Quick Actions Engine Tests")
struct QuickActionsTests {
    // MARK: - Fixture Helpers

    private func makeTempDir(_ name: String = "QuickActionsTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeFileItem(at url: URL) -> ShelfItem {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        let size = exists && !isDir.boolValue
            ? ((try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value)
            : nil
        let payload = FilePayload(
            url: url,
            displayName: url.lastPathComponent,
            isDirectory: isDir.boolValue,
            fileSizeBytes: size
        )
        return ShelfItem(payload: .file(payload))
    }

    /// Creates a synthetic PNG or JPEG image with optional Display P3 color space, transparency, EXIF orientation, and GPS metadata.
    private func createTestImageFile(
        at url: URL,
        width: Int,
        height: Int,
        format: ImageConvertFormat = .png,
        colorSpaceName: CFString = CGColorSpace.sRGB,
        halfTransparentLeft: Bool = false,
        exifOrientation: Int? = nil,
        includeGPSMetadata: Bool = false,
        noisyPattern: Bool = false
    ) throws {
        let cgImage = try makeSyntheticCGImage(
            width: width,
            height: height,
            colorSpaceName: colorSpaceName,
            halfTransparentLeft: halfTransparentLeft,
            noisyPattern: noisyPattern
        )

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, format.utTypeIdentifier as CFString, 1, nil) else {
            throw QuickActionError.operationFailed("Could not create test image destination")
        }

        var props: [CFString: Any] = [:]
        if let exifOrientation {
            props[kCGImagePropertyOrientation] = exifOrientation
        }
        if includeGPSMetadata {
            props[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 10.7769,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 106.7009,
                kCGImagePropertyGPSLongitudeRef: "E"
            ]
        }
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 1.0
        }

        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw QuickActionError.operationFailed("Could not finalize test image")
        }
    }

    private func makeSyntheticCGImage(
        width: Int,
        height: Int,
        colorSpaceName: CFString = CGColorSpace.sRGB,
        halfTransparentLeft: Bool = false,
        noisyPattern: Bool = false
    ) throws -> CGImage {
        let colorSpace = CGColorSpace(name: colorSpaceName) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = halfTransparentLeft ? .premultipliedLast : .noneSkipLast
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) else {
            throw QuickActionError.operationFailed("Could not create CGContext")
        }

        if halfTransparentLeft {
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            if let red = CGColor(colorSpace: colorSpace, components: [0.95, 0.1, 0.1, 1.0]) {
                ctx.setFillColor(red)
                ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
            }
        } else if noisyPattern {
            // Draw rich deterministic color stripes/checkerboard so lossy compression shows measurable savings.
            for y in stride(from: 0, to: height, by: 4) {
                for x in stride(from: 0, to: width, by: 4) {
                    let r = CGFloat(((x * 7 + y * 13) % 256)) / 255.0
                    let g = CGFloat(((x * 11 + y * 5) % 256)) / 255.0
                    let b = CGFloat(((x * 3 + y * 17) % 256)) / 255.0
                    ctx.setFillColor(red: r, green: g, blue: b, alpha: 1.0)
                    ctx.fill(CGRect(x: x, y: y, width: 4, height: 4))
                }
            }
        } else {
            if let blue = CGColor(colorSpace: colorSpace, components: [0.15, 0.45, 0.90, 1.0]) {
                ctx.setFillColor(blue)
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
        }

        guard let img = ctx.makeImage() else {
            throw QuickActionError.operationFailed("Could not make CGImage")
        }
        return img
    }

    private func makePNGData(from cgImage: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw QuickActionError.operationFailed("Could not create PNG destination")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw QuickActionError.operationFailed("Could not finalize PNG data")
        }
        return data as Data
    }

    /// Renders crisp black text on a white canvas for deterministic Vision OCR testing.
    private func renderTextImageData(lines: [String], width: Int = 900, height: Int = 280) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw QuickActionError.operationFailed("Failed to allocate OCR test context")
        }

        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 44, weight: .semibold),
            .foregroundColor: NSColor.black
        ]
        var y = CGFloat(height) - 92.0
        for line in lines {
            NSString(string: line).draw(at: NSPoint(x: 44, y: y), withAttributes: attrs)
            y -= 72.0
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = ctx.makeImage() else {
            throw QuickActionError.operationFailed("Failed to create OCR test CGImage")
        }
        return try makePNGData(from: cgImage)
    }

    private func createPDFFile(at url: URL, pageCount: Int, userPassword: String? = nil, pageImageData: Data? = nil) throws {
        let doc = PDFDocument()
        let imgData: Data
        if let pageImageData {
            imgData = pageImageData
        } else {
            let cg = try makeSyntheticCGImage(width: 300, height: 400)
            imgData = try makePNGData(from: cg)
        }
        guard let nsImage = NSImage(data: imgData) else {
            throw QuickActionError.operationFailed("Could not create NSImage for test PDF")
        }
        for i in 0..<pageCount {
            guard let page = PDFPage(image: nsImage) else {
                throw QuickActionError.operationFailed("Could not create PDFPage")
            }
            doc.insert(page, at: i)
        }

        var options: [PDFDocumentWriteOption: Any] = [:]
        if let userPassword {
            options[.userPasswordOption] = userPassword
            options[.ownerPasswordOption] = "owner-\(userPassword)"
        }
        guard doc.write(to: url, withOptions: options) else {
            throw QuickActionError.operationFailed("Could not write test PDF")
        }
    }

    private func readPixelRGBA(from image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    private func extractZipEntries(zipURL: URL, into extractDir: URL) throws -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-x", "-k", zipURL.path, extractDir.path]
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        let enumerator = FileManager.default.enumerator(at: extractDir, includingPropertiesForKeys: nil)
        var relativePaths: [String] = []
        let basePath = extractDir.standardizedFileURL.path
        while let fileURL = enumerator?.nextObject() as? URL {
            let full = fileURL.standardizedFileURL.path
            if full.hasPrefix(basePath + "/") {
                relativePaths.append(String(full.dropFirst(basePath.count + 1)))
            }
        }
        return relativePaths.sorted()
    }

    // MARK: - 1. ZipCompressionAction Tests

    @Test("ZipCompressionAction compresses Vietnamese file, handles collisions, and avoids leaking temp paths")
    func zipSingleFileAndCollisionSafety() async throws {
        let tempDir = try makeTempDir("ZipSingle")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("Báo cáo Q4 — Tổng hợp.txt")
        let content = Data("Dữ liệu tiếng Việt NFC hoàn chỉnh 2026.".utf8)
        try content.write(to: fileURL)

        let item = makeFileItem(at: fileURL)

        let res1 = try await ZipCompressionAction.compress(items: [item], destinationDirectory: tempDir)
        #expect(res1.outputURLs.count == 1)
        let zip1 = res1.outputURLs[0]
        #expect(zip1.lastPathComponent == "Báo cáo Q4 — Tổng hợp.zip")
        #expect(FileManager.default.fileExists(atPath: zip1.path))

        // Second compression produces collision-safe "… 2.zip"
        let res2 = try await ZipCompressionAction.compress(items: [item], destinationDirectory: tempDir)
        let zip2 = res2.outputURLs[0]
        #expect(zip2.lastPathComponent == "Báo cáo Q4 — Tổng hợp 2.zip")

        // Unpack and verify exact filename without enclosing temp directory leak
        let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        let entries = try extractZipEntries(zipURL: zip1, into: unpackDir)
        #expect(entries == ["Báo cáo Q4 — Tổng hợp.txt"])
        #expect(try Data(contentsOf: unpackDir.appendingPathComponent("Báo cáo Q4 — Tổng hợp.txt")) == content)

        // Single directory compression preserves folder root via --keepParent
        let folderURL = tempDir.appendingPathComponent("Thư mục ảnh", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let nestedFile = folderURL.appendingPathComponent("ảnh 1.txt")
        try Data("nested".utf8).write(to: nestedFile)

        let folderRes = try await ZipCompressionAction.compress(
            items: [makeFileItem(at: folderURL)],
            destinationDirectory: tempDir
        )
        #expect(folderRes.outputURLs[0].lastPathComponent == "Thư mục ảnh.zip")
        let unpackFolderDir = tempDir.appendingPathComponent("unpacked_folder", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackFolderDir, withIntermediateDirectories: true)
        let folderEntries = try extractZipEntries(zipURL: folderRes.outputURLs[0], into: unpackFolderDir)
        #expect(folderEntries.contains("Thư mục ảnh/ảnh 1.txt"))

        // Cancelled task fails cleanly with QuickActionError.cancelled and leaves no partial zip
        let cancelOutDir = tempDir.appendingPathComponent("cancel_out", isDirectory: true)
        try FileManager.default.createDirectory(at: cancelOutDir, withIntermediateDirectories: true)
        let cancelledTask = Task {
            try await ZipCompressionAction.compress(items: [item], destinationDirectory: cancelOutDir)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            // If fast enough to complete before cancel took effect, that's also non-crashing
        } catch let error as QuickActionError {
            #expect(error == .cancelled)
            let leftover = (try? FileManager.default.contentsOfDirectory(atPath: cancelOutDir.path)) ?? []
            #expect(leftover.isEmpty)
        }
    }

    @Test("ZipCompressionAction stages multi-item mixed payloads with duplicate filenames and virtual items cleanly")
    func zipMultiItemMixedAndVirtualPayloads() async throws {
        let tempDir = try makeTempDir("ZipMulti")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dirA = tempDir.appendingPathComponent("A", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let dup1 = dirA.appendingPathComponent("notes.txt")
        let dup2 = dirB.appendingPathComponent("notes.txt")
        try Data("from-A".utf8).write(to: dup1)
        try Data("from-B".utf8).write(to: dup2)

        let virtualCG = try makeSyntheticCGImage(width: 40, height: 40)
        let virtualPNG = try makePNGData(from: virtualCG)

        let items: [ShelfItem] = [
            makeFileItem(at: dup1),
            makeFileItem(at: dup2),
            ShelfItem(payload: .image(ImagePayload(pngData: virtualPNG, pixelWidth: 40, pixelHeight: 40, suggestedFileName: "clip.png"))),
            ShelfItem(payload: .text(TextPayload(plainText: "Ghi chú nhanh"))),
            ShelfItem(payload: .url(URLPayload(url: URL(string: "https://apple.com")!, title: "Apple")))
        ]

        let outDir = tempDir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let result = try await ZipCompressionAction.compress(
            items: items,
            archiveBaseName: "Bundle",
            destinationDirectory: outDir
        )
        #expect(result.outputURLs.count == 1)
        let zipURL = result.outputURLs[0]
        #expect(zipURL.lastPathComponent == "Bundle.zip")

        let unpackDir = tempDir.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        let entries = try extractZipEntries(zipURL: zipURL, into: unpackDir)

        // Ensure no internal QuickShelfZip UUID folder leaked
        #expect(entries.allSatisfy { !$0.contains("QuickShelfZip-") })
        #expect(entries.contains("Bundle/notes.txt"))
        #expect(entries.contains("Bundle/notes 2.txt"))
        #expect(entries.contains("Bundle/clip.png"))
        #expect(entries.contains("Bundle/Apple.webloc"))
        #expect(entries.contains { $0.hasPrefix("Bundle/") && $0.hasSuffix(".txt") && $0.contains("Ghi chú") })
    }

    @Test("ZipCompressionAction rejects empty items, missing files, and iCloud placeholders")
    func zipErrorHandling() async throws {
        await #expect(throws: QuickActionError.self) {
            _ = try await ZipCompressionAction.compress(items: [])
        }

        let tempDir = try makeTempDir("ZipErrors")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("missing.txt")
        let missingItem = ShelfItem(payload: .file(FilePayload(url: missingURL, displayName: "missing.txt", isDirectory: false, fileSizeBytes: 10)))
        do {
            _ = try await ZipCompressionAction.compress(items: [missingItem], destinationDirectory: tempDir)
            Issue.record("Expected fileNotFound error")
        } catch let error as QuickActionError {
            #expect(error == .fileNotFound(missingURL.standardizedFileURL))
        }

        let icloudURL = tempDir.appendingPathComponent(".Report.pdf.icloud")
        try Data("placeholder".utf8).write(to: icloudURL)
        let icloudItem = makeFileItem(at: icloudURL)
        do {
            _ = try await ZipCompressionAction.compress(items: [icloudItem], destinationDirectory: tempDir)
            Issue.record("Expected iCloudNotDownloaded error")
        } catch let error as QuickActionError {
            #expect(error == .iCloudNotDownloaded(icloudURL.standardizedFileURL))
        }
    }

    // MARK: - 2. PDFMergeAction Tests

    @Test("PDFMergeAction combines PDFs, EXIF-rotated JPEG, PNG, and virtual images with collision-safe naming")
    func pdfMergePDFAndImagesWithEXIFOrientation() async throws {
        let tempDir = try makeTempDir("PDFMerge")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("Deck.pdf")
        try createPDFFile(at: pdfURL, pageCount: 2)

        // Raw 240x120 JPEG with EXIF orientation 6 (90° CW -> displayed 120x240 portrait!)
        let rotatedJPG = tempDir.appendingPathComponent("portrait_exif6.jpg")
        try createTestImageFile(at: rotatedJPG, width: 240, height: 120, format: .jpeg, exifOrientation: 6)

        let virtualCG = try makeSyntheticCGImage(width: 200, height: 100)
        let virtualPNG = try makePNGData(from: virtualCG)

        let items: [ShelfItem] = [
            makeFileItem(at: pdfURL),
            makeFileItem(at: rotatedJPG),
            ShelfItem(payload: .image(ImagePayload(pngData: virtualPNG, pixelWidth: 200, pixelHeight: 100, suggestedFileName: "diagram.png")))
        ]

        let res1 = try await PDFMergeAction.merge(items: items, outputBaseName: "Combined", destinationDirectory: tempDir)
        #expect(res1.outputURLs.count == 1)
        let merged1 = res1.outputURLs[0]
        #expect(merged1.lastPathComponent == "Combined.pdf")

        let doc = try #require(PDFDocument(url: merged1))
        #expect(doc.pageCount == 4)

        // Page index 2 is `portrait_exif6.jpg`: EXIF orientation 6 must yield portrait page (height > width)
        let rotatedPage = try #require(doc.page(at: 2))
        let rotatedBounds = rotatedPage.bounds(for: .mediaBox)
        #expect(rotatedBounds.height > rotatedBounds.width)

        // Page index 3 is landscape virtual image (width > height)
        let landscapePage = try #require(doc.page(at: 3))
        let landscapeBounds = landscapePage.bounds(for: .mediaBox)
        #expect(landscapeBounds.width > landscapeBounds.height)

        // Collision-safe second merge
        let res2 = try await PDFMergeAction.merge(items: items, outputBaseName: "Combined", destinationDirectory: tempDir)
        #expect(res2.outputURLs[0].lastPathComponent == "Combined 2.pdf")
    }

    @Test("PDFMergeAction reports encrypted and corrupt PDFs gracefully with typed errors")
    func pdfMergeEncryptedAndCorruptErrors() async throws {
        let tempDir = try makeTempDir("PDFErrors")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let encryptedURL = tempDir.appendingPathComponent("Secret.pdf")
        try createPDFFile(at: encryptedURL, pageCount: 1, userPassword: "password123")
        do {
            _ = try await PDFMergeAction.merge(items: [makeFileItem(at: encryptedURL)], destinationDirectory: tempDir)
            Issue.record("Expected encryptedPDF error")
        } catch let error as QuickActionError {
            #expect(error == .encryptedPDF(encryptedURL.standardizedFileURL))
        }

        let corruptURL = tempDir.appendingPathComponent("Broken.pdf")
        try Data("NOT A REAL PDF FILE".utf8).write(to: corruptURL)
        do {
            _ = try await PDFMergeAction.merge(items: [makeFileItem(at: corruptURL)], destinationDirectory: tempDir)
            Issue.record("Expected operationFailed for corrupt PDF")
        } catch let error as QuickActionError {
            if case .operationFailed = error {
                // Expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }

    // MARK: - 3. ImageProcessingAction Tests

    @Test("ImageProcessingAction resize preserves aspect ratio, bakes EXIF orientation, and respects allowUpscale")
    func imageResizeAndEXIFOrientation() async throws {
        let tempDir = try makeTempDir("ImageResize")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1600x800 landscape PNG -> max800 => 800x400
        let wideURL = tempDir.appendingPathComponent("Ảnh gốc.png")
        try createTestImageFile(at: wideURL, width: 1600, height: 800, format: .png)

        let res = try await ImageProcessingAction.resize(
            items: [makeFileItem(at: wideURL)],
            options: ImageResizeOptions(preset: .max800, outputDirectory: tempDir)
        )
        #expect(res.outputURLs.count == 1)
        let outURL = res.outputURLs[0]
        #expect(outURL != wideURL)

        let meta = await FileMetadataInspector.inspect(item: makeFileItem(at: outURL))
        #expect(meta.pixelWidth == 800)
        #expect(meta.pixelHeight == 400)

        // Small 200x100 with allowUpscale = false stays 200x100; with allowUpscale = true -> 400x200
        let smallURL = tempDir.appendingPathComponent("small.png")
        try createTestImageFile(at: smallURL, width: 200, height: 100, format: .png)

        let noUp = try await ImageProcessingAction.resize(
            items: [makeFileItem(at: smallURL)],
            options: ImageResizeOptions(preset: nil, maxPixelDimension: 400, allowUpscale: false, outputDirectory: tempDir)
        )
        let noUpMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: noUp.outputURLs[0]))
        #expect(noUpMeta.pixelWidth == 200)
        #expect(noUpMeta.pixelHeight == 100)

        let withUp = try await ImageProcessingAction.resize(
            items: [makeFileItem(at: smallURL)],
            options: ImageResizeOptions(preset: nil, maxPixelDimension: 400, allowUpscale: true, outputDirectory: tempDir)
        )
        let withUpMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: withUp.outputURLs[0]))
        #expect(withUpMeta.pixelWidth == 400)
        #expect(withUpMeta.pixelHeight == 200)

        // EXIF orientation 6 (raw 240x120 -> portrait 120x240) resized to max 120 => upright 60x120 with orientation == 1
        let exifURL = tempDir.appendingPathComponent("iphone_portrait.jpg")
        try createTestImageFile(at: exifURL, width: 240, height: 120, format: .jpeg, exifOrientation: 6)

        let exifRes = try await ImageProcessingAction.resize(
            items: [makeFileItem(at: exifURL)],
            options: ImageResizeOptions(preset: nil, maxPixelDimension: 120, outputDirectory: tempDir)
        )
        let exifOut = exifRes.outputURLs[0]
        let src = try #require(CGImageSourceCreateWithURL(exifOut as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        #expect((props[kCGImagePropertyPixelWidth] as? Int) == 60)
        #expect((props[kCGImagePropertyPixelHeight] as? Int) == 120)
        #expect(((props[kCGImagePropertyOrientation] as? Int) ?? 1) == 1)
    }

    @Test("ImageProcessingAction converts alpha Display P3 PNG to JPEG with white matte and preserved Display P3 profile")
    func imageConvertAlphaToJPEGWhiteMatteAndDisplayP3() async throws {
        let tempDir = try makeTempDir("ImageConvertP3")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let p3AlphaPNG = tempDir.appendingPathComponent("logo_p3.png")
        try createTestImageFile(
            at: p3AlphaPNG,
            width: 120,
            height: 80,
            format: .png,
            colorSpaceName: CGColorSpace.displayP3,
            halfTransparentLeft: true
        )

        let res = try await ImageProcessingAction.convert(
            items: [makeFileItem(at: p3AlphaPNG)],
            to: .jpeg,
            quality: 0.92,
            outputDirectory: tempDir
        )
        #expect(res.outputURLs.count == 1)
        let jpegURL = res.outputURLs[0]
        #expect(jpegURL.pathExtension == "jpg")

        let source = try #require(CGImageSourceCreateWithURL(jpegURL as CFURL, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

        // Preserve Display P3 color space
        #expect(decoded.colorSpace?.name == CGColorSpace.displayP3)

        // Formerly transparent left half must be composited onto WHITE (not black!)
        let leftPixel = try #require(readPixelRGBA(from: decoded, x: 20, y: 40))
        #expect(leftPixel.r >= 245 && leftPixel.g >= 245 && leftPixel.b >= 245)

        // Opaque red right half must remain strongly red
        let rightPixel = try #require(readPixelRGBA(from: decoded, x: 95, y: 40))
        #expect(rightPixel.r >= 210 && rightPixel.g <= 50 && rightPixel.b <= 50)

        // Supported formats check & WebP fallback safety
        let supported = ImageConvertFormat.supportedFormats()
        #expect(supported.contains(.jpeg))
        #expect(supported.contains(.png))
        #expect(supported.contains(.tiff))

        if supported.contains(.heic) {
            let heicRes = try await ImageProcessingAction.convert(
                items: [makeFileItem(at: p3AlphaPNG)],
                to: .heic,
                outputDirectory: tempDir
            )
            #expect(FileManager.default.fileExists(atPath: heicRes.outputURLs[0].path))
        }

        if supported.contains(.webp) {
            let webpRes = try await ImageProcessingAction.convert(
                items: [makeFileItem(at: p3AlphaPNG)],
                to: .webp,
                outputDirectory: tempDir
            )
            #expect(FileManager.default.fileExists(atPath: webpRes.outputURLs[0].path))
        } else {
            do {
                _ = try await ImageProcessingAction.convert(
                    items: [makeFileItem(at: p3AlphaPNG)],
                    to: .webp,
                    outputDirectory: tempDir
                )
                Issue.record("Expected unsupportedFormat for WebP when encoder unavailable")
            } catch let error as QuickActionError {
                if case .unsupportedFormat = error {
                    // Expected graceful fallback
                } else {
                    Issue.record("Unexpected error: \(error)")
                }
            }
        }
    }

    @Test("ImageProcessingAction compress strips GPS metadata, reduces file size, and reports savings")
    func imageCompressAndStripMetadata() async throws {
        let tempDir = try makeTempDir("ImageCompress")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let photoURL = tempDir.appendingPathComponent("photo_gps.jpg")
        try createTestImageFile(
            at: photoURL,
            width: 640,
            height: 480,
            format: .jpeg,
            includeGPSMetadata: true,
            noisyPattern: true
        )

        // Confirm GPS exists on source
        let beforeSrc = try #require(CGImageSourceCreateWithURL(photoURL as CFURL, nil))
        let beforeProps = try #require(CGImageSourceCopyPropertiesAtIndex(beforeSrc, 0, nil) as? [CFString: Any])
        #expect(beforeProps[kCGImagePropertyGPSDictionary] != nil)

        let res = try await ImageProcessingAction.compress(
            items: [makeFileItem(at: photoURL)],
            options: ImageCompressOptions(quality: 0.55, stripMetadata: true, outputDirectory: tempDir)
        )
        #expect(res.outputURLs.count == 1)
        let compressedURL = res.outputURLs[0]
        #expect(compressedURL != photoURL)

        let origSize = try #require((try FileManager.default.attributesOfItem(atPath: photoURL.path)[.size] as? NSNumber)?.int64Value)
        let newSize = try #require((try FileManager.default.attributesOfItem(atPath: compressedURL.path)[.size] as? NSNumber)?.int64Value)
        #expect(newSize < origSize)
        #expect(res.title.contains("Saved"))
        #expect(res.savingsDescription?.contains("Saved") == true)

        // Confirm GPS dictionary was stripped
        let afterSrc = try #require(CGImageSourceCreateWithURL(compressedURL as CFURL, nil))
        let afterProps = try #require(CGImageSourceCopyPropertiesAtIndex(afterSrc, 0, nil) as? [CFString: Any])
        #expect(afterProps[kCGImagePropertyGPSDictionary] == nil)

        // Corrupt image file reports typed error (never crashes)
        let corruptPNG = tempDir.appendingPathComponent("corrupt.png")
        try Data("not-an-image".utf8).write(to: corruptPNG)
        do {
            _ = try await ImageProcessingAction.convert(items: [makeFileItem(at: corruptPNG)], to: .jpeg, outputDirectory: tempDir)
            Issue.record("Expected operationFailed for corrupt image")
        } catch let error as QuickActionError {
            if case .operationFailed = error {
                // Expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }

        // Virtual ImagePayload works end-to-end with resize + convert
        let vCG = try makeSyntheticCGImage(width: 400, height: 200)
        let vPNG = try makePNGData(from: vCG)
        let virtualItem = ShelfItem(payload: .image(ImagePayload(pngData: vPNG, pixelWidth: 400, pixelHeight: 200, suggestedFileName: "clipboard.png")))
        let virtualResize = try await ImageProcessingAction.resize(
            items: [virtualItem],
            options: ImageResizeOptions(preset: .percent50, outputDirectory: tempDir)
        )
        let virtualMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: virtualResize.outputURLs[0]))
        #expect(virtualMeta.pixelWidth == 200)
        #expect(virtualMeta.pixelHeight == 100)
    }

    // MARK: - 4. OCRExtractAction Tests

    @Test("OCRExtractAction recognizes text from image Data, image file URL, PDF file, and handles blank image cleanly")
    func ocrExtractFromDataFileAndPDF() async throws {
        let tempDir = try makeTempDir("OCR")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let textImageData = try renderTextImageData(lines: ["QuickShelf 2026", "Xin chào Việt Nam"])
        let imageFileURL = tempDir.appendingPathComponent("ocr_sample.png")
        try textImageData.write(to: imageFileURL)

        let pdfFileURL = tempDir.appendingPathComponent("ocr_doc.pdf")
        try createPDFFile(at: pdfFileURL, pageCount: 1, pageImageData: textImageData)

        // Blank solid white image (0 text)
        let blankCG = try makeSyntheticCGImage(width: 200, height: 100)
        let blankData = try makePNGData(from: blankCG)

        let items: [ShelfItem] = [
            ShelfItem(payload: .image(ImagePayload(pngData: textImageData, pixelWidth: 900, pixelHeight: 280, suggestedFileName: "virtual.png"))),
            makeFileItem(at: imageFileURL),
            makeFileItem(at: pdfFileURL),
            ShelfItem(payload: .image(ImagePayload(pngData: blankData, pixelWidth: 200, pixelHeight: 100, suggestedFileName: "blank.png")))
        ]

        let result = try await OCRExtractAction.extractText(from: items)
        #expect(result.processedCount == 4)
        #expect(result.emptyCount == 1)
        #expect(result.combinedText.localizedCaseInsensitiveContains("QuickShelf"))
        #expect(result.combinedText.contains("2026"))

        // Direct Data & URL convenience helpers
        let directDataText = try await OCRExtractAction.extractText(fromImageData: textImageData)
        #expect(directDataText.localizedCaseInsensitiveContains("QuickShelf"))

        let directURLText = try await OCRExtractAction.extractText(fromFileURL: imageFileURL)
        #expect(directURLText.localizedCaseInsensitiveContains("QuickShelf"))

        // Encrypted PDF fails gracefully with .encryptedPDF; non-image/PDF items fail with .noEligibleItems
        let lockedPDF = tempDir.appendingPathComponent("locked_ocr.pdf")
        try createPDFFile(at: lockedPDF, pageCount: 1, userPassword: "secret")
        do {
            _ = try await OCRExtractAction.extractText(from: [makeFileItem(at: lockedPDF)])
            Issue.record("Expected encryptedPDF error")
        } catch let error as QuickActionError {
            #expect(error == .encryptedPDF(lockedPDF.standardizedFileURL))
        }

        await #expect(throws: QuickActionError.self) {
            _ = try await OCRExtractAction.extractText(from: [ShelfItem(payload: .text(TextPayload(plainText: "plain")))])
        }
    }

    // MARK: - 5. BatchRenameAction Tests

    @Test("BatchRenameAction supports prefix/suffix/find-replace/sequential, Vietnamese names, case-only APFS rename, and cyclic swaps")
    func batchRenameRulesCaseOnlyAndCyclicSwap() async throws {
        let tempDir = try makeTempDir("BatchRename")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Prefix, suffix (before extension!), find-and-replace, sequential preview
        let f1 = tempDir.appendingPathComponent("Báo cáo.pdf")
        let f2 = tempDir.appendingPathComponent("Ảnh chụp.png")
        try Data("pdf".utf8).write(to: f1)
        try Data("png".utf8).write(to: f2)
        let items = [makeFileItem(at: f1), makeFileItem(at: f2)]

        let prefixRows = BatchRenameAction.preview(items: items, rule: .addPrefix("2026_"))
        #expect(prefixRows.map(\.proposedURL.lastPathComponent) == ["2026_Báo cáo.pdf", "2026_Ảnh chụp.png"])
        #expect(prefixRows.allSatisfy { !$0.hasConflict })

        let suffixRows = BatchRenameAction.preview(items: items, rule: .addSuffix("_final"))
        #expect(suffixRows.map(\.proposedURL.lastPathComponent) == ["Báo cáo_final.pdf", "Ảnh chụp_final.png"])

        let replaceRows = BatchRenameAction.preview(
            items: items,
            rule: .findAndReplace(find: "báo cáo", replace: "Tổng hợp", caseSensitive: false)
        )
        #expect(replaceRows[0].proposedURL.lastPathComponent == "Tổng hợp.pdf")
        #expect(replaceRows[1].proposedURL.lastPathComponent == "Ảnh chụp.png")

        let seqRows = BatchRenameAction.preview(
            items: items,
            rule: .sequential(baseName: "Tài liệu", startIndex: 1, zeroPadWidth: 3)
        )
        #expect(seqRows.map(\.proposedURL.lastPathComponent) == ["Tài liệu_001.pdf", "Tài liệu_002.png"])
        let seqExecuted = try await BatchRenameAction.execute(plan: seqRows)
        #expect(seqExecuted.count == 2)
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("Tài liệu_001.pdf").path))
        #expect(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("Tài liệu_002.png").path))

        // 2. Two-phase APFS case-only rename: `foo.png` -> `FOO.png`
        let lowerURL = tempDir.appendingPathComponent("foo.png")
        let lowerBytes = Data("case-only-bytes".utf8)
        try lowerBytes.write(to: lowerURL)
        let lowerItem = makeFileItem(at: lowerURL)
        let casePlan = BatchRenameAction.preview(
            items: [lowerItem],
            rule: .findAndReplace(find: "foo", replace: "FOO", caseSensitive: true)
        )
        #expect(casePlan.count == 1)
        #expect(casePlan[0].hasConflict == false)
        #expect(casePlan[0].proposedURL.lastPathComponent == "FOO.png")

        _ = try await BatchRenameAction.execute(plan: casePlan)
        let dirNames = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(dirNames.contains("FOO.png"))
        #expect(!dirNames.contains("foo.png"))
        #expect(try Data(contentsOf: tempDir.appendingPathComponent("FOO.png")) == lowerBytes)

        // 3. Cyclic swap: `a.txt` <-> `b.txt`
        let urlA = tempDir.appendingPathComponent("a.txt")
        let urlB = tempDir.appendingPathComponent("b.txt")
        try Data("ALPHA".utf8).write(to: urlA)
        try Data("BETA".utf8).write(to: urlB)
        let itemA = makeFileItem(at: urlA)
        let itemB = makeFileItem(at: urlB)

        let swapPlan = [
            BatchRenamePreviewRow(itemID: itemA.id, originalURL: urlA, proposedURL: urlB, hasConflict: false),
            BatchRenamePreviewRow(itemID: itemB.id, originalURL: urlB, proposedURL: urlA, hasConflict: false)
        ]
        _ = try await BatchRenameAction.execute(plan: swapPlan)
        #expect(try Data(contentsOf: urlA) == Data("BETA".utf8))
        #expect(try Data(contentsOf: urlB) == Data("ALPHA".utf8))
    }

    @Test("BatchRenameAction detects collisions and performs atomic rollback on mid-Phase-2 failure")
    func batchRenameCollisionAndAtomicRollback() async throws {
        let tempDir = try makeTempDir("BatchRollback")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let existing = tempDir.appendingPathComponent("taken.txt")
        let src1 = tempDir.appendingPathComponent("one.txt")
        let src2 = tempDir.appendingPathComponent("two.txt")
        let src3 = tempDir.appendingPathComponent("three.txt")
        try Data("TAKEN".utf8).write(to: existing)
        try Data("ONE".utf8).write(to: src1)
        try Data("TWO".utf8).write(to: src2)
        try Data("THREE".utf8).write(to: src3)

        // Collision with existing disk file detected in preview and rejected on execute
        let collidingPreview = BatchRenameAction.preview(
            items: [makeFileItem(at: src1)],
            rule: .findAndReplace(find: "one", replace: "taken", caseSensitive: true)
        )
        #expect(collidingPreview[0].hasConflict == true)
        await #expect(throws: QuickActionError.self) {
            _ = try await BatchRenameAction.execute(plan: collidingPreview)
        }
        #expect(FileManager.default.fileExists(atPath: src1.path))

        // Duplicate target within same batch detected
        let dupPreview = BatchRenameAction.preview(
            items: [makeFileItem(at: src1), makeFileItem(at: src2)],
            rule: .sequential(baseName: "same", startIndex: 1, zeroPadWidth: 1)
        )
        #expect(dupPreview.allSatisfy { !$0.hasConflict })

        let collidingBatchPlan = [
            BatchRenamePreviewRow(itemID: UUID(), originalURL: src1, proposedURL: tempDir.appendingPathComponent("dup.txt"), hasConflict: false),
            BatchRenamePreviewRow(itemID: UUID(), originalURL: src2, proposedURL: tempDir.appendingPathComponent("DUP.txt"), hasConflict: false)
        ]
        await #expect(throws: QuickActionError.self) {
            _ = try await BatchRenameAction.execute(plan: collidingBatchPlan)
        }

        // Inject failure during Phase 2 (after all 3 Phase 1 moves + 1 Phase 2 move succeed -> fail on move #5!)
        let validPlan = BatchRenameAction.preview(
            items: [makeFileItem(at: src1), makeFileItem(at: src2), makeFileItem(at: src3)],
            rule: .addPrefix("renamed_")
        )
        #expect(validPlan.allSatisfy { !$0.hasConflict })

        let failingFM = FailingPhase2MoveFileManager(failOnMoveNumber: 5)
        await #expect(throws: QuickActionError.self) {
            _ = try await BatchRenameAction.execute(plan: validPlan, fileManager: failingFM)
        }

        // Verify ALL 3 originals are completely restored and ZERO temp staging files remain!
        #expect(try Data(contentsOf: src1) == Data("ONE".utf8))
        #expect(try Data(contentsOf: src2) == Data("TWO".utf8))
        #expect(try Data(contentsOf: src3) == Data("THREE".utf8))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(remaining.allSatisfy { !$0.hasPrefix(".quickshelf-rename-") })
        #expect(!remaining.contains("renamed_one.txt"))

        // Sanitization of forbidden characters (`/`, `:`, `\0`) and empty-stem conflict detection
        let sanitizedPreview = BatchRenameAction.preview(
            items: [makeFileItem(at: src1)],
            rule: .addPrefix("bad/prefix:name\0_")
        )
        #expect(sanitizedPreview[0].proposedURL.lastPathComponent == "badprefixname_one.txt")
        #expect(sanitizedPreview[0].hasConflict == false)

        let emptyStemPreview = BatchRenameAction.preview(
            items: [makeFileItem(at: src1)],
            rule: .findAndReplace(find: "one", replace: "", caseSensitive: true)
        )
        #expect(emptyStemPreview[0].hasConflict == true)
    }

    // MARK: - 6. FileMetadataInspector Tests

    @Test("FileMetadataInspector inspects images (with EXIF orientation), PDFs, encrypted PDFs, folders, and virtual items")
    func fileMetadataInspection() async throws {
        let tempDir = try makeTempDir("Metadata")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rotatedJPG = tempDir.appendingPathComponent("exif6.jpg")
        try createTestImageFile(at: rotatedJPG, width: 320, height: 180, format: .jpeg, exifOrientation: 6)
        let imgMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: rotatedJPG))
        #expect(imgMeta.pixelWidth == 180)
        #expect(imgMeta.pixelHeight == 320)
        #expect((imgMeta.byteSize ?? 0) > 0)
        #expect(imgMeta.formattedSummary.contains("180×320"))

        let pdfURL = tempDir.appendingPathComponent("slides.pdf")
        try createPDFFile(at: pdfURL, pageCount: 3)
        let pdfMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: pdfURL))
        #expect(pdfMeta.pdfPageCount == 3)
        #expect(pdfMeta.formattedSummary.contains("3 pages"))

        let lockedPDF = tempDir.appendingPathComponent("locked.pdf")
        try createPDFFile(at: lockedPDF, pageCount: 2, userPassword: "pw")
        let lockedMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: lockedPDF))
        #expect(lockedMeta.pdfPageCount == nil)
        #expect(lockedMeta.formattedSummary.contains("Locked PDF"))

        let folderURL = tempDir.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let folderMeta = await FileMetadataInspector.inspect(item: makeFileItem(at: folderURL))
        #expect(folderMeta.byteSize == nil)
        #expect(folderMeta.formattedSummary.isEmpty == false)

        let virtualImg = ShelfItem(payload: .image(ImagePayload(pngData: Data(repeating: 0xAA, count: 2048), pixelWidth: 640, pixelHeight: 480, suggestedFileName: "shot.png")))
        let vImgMeta = await FileMetadataInspector.inspect(item: virtualImg)
        #expect(vImgMeta.pixelWidth == 640)
        #expect(vImgMeta.pixelHeight == 480)
        #expect(vImgMeta.formattedSummary.contains("640×480"))

        let textItem = ShelfItem(payload: .text(TextPayload(plainText: "Hello QuickShelf")))
        let textMeta = await FileMetadataInspector.inspect(item: textItem)
        #expect(textMeta.formattedSummary.contains("16 chars"))

        let urlItem = ShelfItem(payload: .url(URLPayload(url: URL(string: "https://developer.apple.com/documentation")!)))
        let urlMeta = await FileMetadataInspector.inspect(item: urlItem)
        #expect(urlMeta.formattedSummary == "developer.apple.com")
    }

    // MARK: - 7. OpenWithResolver Tests

    @Test("OpenWithResolver computes strict intersection across selected files and surfaces default app")
    @MainActor
    func openWithStrictIntersection() throws {
        #expect(OpenWithResolver.commonApplications(for: []).isEmpty)

        let tempDir = try makeTempDir("OpenWith")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let txtURL = tempDir.appendingPathComponent("readme.txt")
        let pngURL = tempDir.appendingPathComponent("image.png")
        try Data("hello".utf8).write(to: txtURL)
        try createTestImageFile(at: pngURL, width: 32, height: 32, format: .png)

        let txtApps = OpenWithResolver.commonApplications(for: [txtURL])
        let pngApps = OpenWithResolver.commonApplications(for: [pngURL])
        #expect(!txtApps.isEmpty)
        #expect(!pngApps.isEmpty)
        #expect(txtApps.allSatisfy { !$0.displayName.isEmpty && !$0.displayName.lowercased().hasSuffix(".app") })

        // Verify default app is placed at index 0 when present
        if let defaultIdx = txtApps.firstIndex(where: \.isDefault) {
            #expect(defaultIdx == 0)
        }

        // Strict intersection invariant across heterogeneous file types
        let common = OpenWithResolver.commonApplications(for: [txtURL, pngURL])
        let txtSet = Set(txtApps.map { $0.bundleURL.standardizedFileURL.path.lowercased() })
        let pngSet = Set(pngApps.map { $0.bundleURL.standardizedFileURL.path.lowercased() })
        let commonSet = Set(common.map { $0.bundleURL.standardizedFileURL.path.lowercased() })
        #expect(commonSet == txtSet.intersection(pngSet))
    }

    // MARK: - 8. SafeTrashAction Tests

    @Test("SafeTrashAction uses FileManager.trashItem ONLY (never removeItem) and pre-validates existence")
    func safeTrashUsesTrashItemOnly() async throws {
        let tempDir = try makeTempDir("SafeTrash")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockTrash = tempDir.appendingPathComponent("MockTrash", isDirectory: true)
        let spyFM = TrashSpyFileManager(mockTrashDirectory: mockTrash)

        let file1 = tempDir.appendingPathComponent("Nháp 1.txt")
        let file2 = tempDir.appendingPathComponent("Nháp 2.txt")
        try Data("draft1".utf8).write(to: file1)
        try Data("draft2".utf8).write(to: file2)

        // Pre-validation: if any file is missing, NONE are trashed
        let missing = tempDir.appendingPathComponent("nope.txt")
        do {
            _ = try await SafeTrashAction.moveToTrash(urls: [file1, missing], fileManager: spyFM)
            Issue.record("Expected fileNotFound error")
        } catch let error as QuickActionError {
            #expect(error == .fileNotFound(missing.standardizedFileURL))
        }
        #expect(FileManager.default.fileExists(atPath: file1.path))
        #expect(spyFM.trashedSources.isEmpty)
        #expect(spyFM.removeItemCallCount == 0)

        // Valid move to trash
        let trashed = try await SafeTrashAction.moveToTrash(urls: [file1, file2], fileManager: spyFM)
        #expect(trashed.count == 2)
        #expect(spyFM.removeItemCallCount == 0)
        #expect(!FileManager.default.fileExists(atPath: file1.path))
        #expect(!FileManager.default.fileExists(atPath: file2.path))
        #expect(FileManager.default.fileExists(atPath: trashed[0].path))
        #expect(FileManager.default.fileExists(atPath: trashed[1].path))

        // Empty list rejected cleanly
        await #expect(throws: QuickActionError.self) {
            _ = try await SafeTrashAction.moveToTrash(urls: [], fileManager: spyFM)
        }
    }

    @Test("SafeTrashAction blocks non-temporary paths under headless test mode while allowing temp files")
    func safeTrashHeadlessTempDirectoryGuard() async throws {
        let tempDir = try makeTempDir("SafeTrashHeadlessGuard")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockTrash = tempDir.appendingPathComponent("MockTrash", isDirectory: true)
        let spyFM = TrashSpyFileManager(mockTrashDirectory: mockTrash)

        let allowedTempFile = tempDir.appendingPathComponent("allowed_temp.txt")
        try Data("ok".utf8).write(to: allowedTempFile)

        // Symlink inside temp pointing outside temp must also be blocked
        let escapedSymlink = tempDir.appendingPathComponent("escape_link")
        try FileManager.default.createSymbolicLink(at: escapedSymlink, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))

        let forbiddenCandidates: [URL] = [
            URL(fileURLWithPath: "/etc/hosts"),
            URL(fileURLWithPath: "/tmp/../etc/hosts"),
            URL(fileURLWithPath: "/tmp"),
            escapedSymlink
        ]

        for forbidden in forbiddenCandidates {
            do {
                _ = try await SafeTrashAction.moveToTrash(urls: [allowedTempFile, forbidden], fileManager: spyFM)
                Issue.record("Expected headless temp-dir guard to block \(forbidden.path)")
            } catch let error as QuickActionError {
                if case .operationFailed = error {
                    // Expected
                } else {
                    Issue.record("Expected operationFailed for \(forbidden.path), got \(error)")
                }
            }
        }

        // Neither allowedTempFile nor any forbidden file was trashed
        #expect(FileManager.default.fileExists(atPath: allowedTempFile.path))
        #expect(spyFM.trashedSources.isEmpty)
        #expect(spyFM.removeItemCallCount == 0)

        // Valid temp file still trashes cleanly
        let trashed = try await SafeTrashAction.moveToTrash(urls: [allowedTempFile], fileManager: spyFM)
        #expect(trashed.count == 1)
        #expect(!FileManager.default.fileExists(atPath: allowedTempFile.path))
        #expect(FileManager.default.fileExists(atPath: trashed[0].path))
        #expect(spyFM.removeItemCallCount == 0)
    }
}
