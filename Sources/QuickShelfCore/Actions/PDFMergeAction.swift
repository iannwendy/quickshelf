import AppKit
import CoreGraphics
import Foundation
import ImageIO
import PDFKit

public enum PDFMergeAction {
    /// Standard US Letter portrait bounds in PDF points (72 DPI) used as max fit envelope for large raster images.
    private static let maxPortraitPageSize = CGSize(width: 612, height: 792)
    private static let maxLandscapePageSize = CGSize(width: 792, height: 612)

    /// Merges PDFs and images (disk files and virtual shelf images) into a single collision-safe PDF off `@MainActor`.
    public static func merge(
        items: [ShelfItem],
        outputBaseName: String = "Merged",
        destinationDirectory: URL? = nil
    ) async throws -> QuickActionResult {
        guard !items.isEmpty else {
            throw QuickActionError.noEligibleItems("Select at least one PDF or image to merge.")
        }

        let workTask = Task.detached(priority: .userInitiated) { () throws -> QuickActionResult in
            try Task.checkCancellation()
            let fm = FileManager.default
            let mergedDocument = PDFDocument()
            var eligibleItemCount = 0

            for item in items {
                try Task.checkCancellation()

                switch item.payload {
                case .file(let filePayload):
                    let url = filePayload.url.standardizedFileURL
                    if QuickActionHelpers.isPDFURL(url) {
                        eligibleItemCount += 1
                        try QuickActionHelpers.validateReadableFile(at: url, fileManager: fm)
                        try appendPDF(at: url, into: mergedDocument)
                    } else if QuickActionHelpers.isImageURL(url) {
                        eligibleItemCount += 1
                        try QuickActionHelpers.validateReadableFile(at: url, fileManager: fm)
                        try appendImageFile(at: url, into: mergedDocument)
                    }

                case .image(let imagePayload):
                    eligibleItemCount += 1
                    try appendImageData(
                        imagePayload.pngData,
                        label: imagePayload.suggestedFileName,
                        into: mergedDocument
                    )

                case .text, .url:
                    continue
                }
            }

            guard eligibleItemCount > 0, mergedDocument.pageCount > 0 else {
                throw QuickActionError.noEligibleItems("No mergeable PDF or image items found.")
            }

            try Task.checkCancellation()

            let destDir = try QuickActionHelpers.defaultOutputDirectory(
                for: items,
                explicit: destinationDirectory,
                fileManager: fm
            )
            let cleanBase = outputBaseName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Merged"
                : outputBaseName
            let outputURL = QuickActionHelpers.uniqueOutputURL(
                in: destDir,
                baseName: cleanBase,
                fileExtension: "pdf",
                fileManager: fm
            )

            guard mergedDocument.write(to: outputURL) else {
                throw QuickActionError.operationFailed("Failed to write merged PDF to '\(outputURL.lastPathComponent)'.")
            }

            let pages = mergedDocument.pageCount
            let pageWord = pages == 1 ? "page" : "pages"
            return QuickActionResult(
                title: "Merged \(pages) \(pageWord) into \(outputURL.lastPathComponent)",
                outputURLs: [outputURL]
            )
        }

        do {
            return try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
            }
        } catch is CancellationError {
            throw QuickActionError.cancelled
        }
    }

    // MARK: - Private Page Builders

    private static func appendPDF(at url: URL, into destination: PDFDocument) throws {
        guard let document = PDFDocument(url: url) else {
            throw QuickActionError.operationFailed(
                "Could not open PDF '\(url.lastPathComponent)'. The file may be corrupted."
            )
        }

        if document.isLocked {
            throw QuickActionError.encryptedPDF(url)
        }

        if document.pageCount == 0 {
            if document.isEncrypted {
                throw QuickActionError.encryptedPDF(url)
            }
            throw QuickActionError.operationFailed("PDF '\(url.lastPathComponent)' contains no pages.")
        }

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let copiedPage = (page.copy() as? PDFPage) ?? page
            destination.insert(copiedPage, at: destination.pageCount)
        }
    }

    private static func appendImageFile(at url: URL, into destination: PDFDocument) throws {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
            throw QuickActionError.operationFailed(
                "Could not decode image '\(url.lastPathComponent)' for PDF merge."
            )
        }
        try appendOrientedCGImage(decoded.image, label: url.lastPathComponent, into: destination)
    }

    private static func appendImageData(_ data: Data, label: String, into destination: PDFDocument) throws {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
            throw QuickActionError.operationFailed("Could not decode image '\(label)' for PDF merge.")
        }
        try appendOrientedCGImage(decoded.image, label: label, into: destination)
    }

    private static func appendOrientedCGImage(_ cgImage: CGImage, label: String, into destination: PDFDocument) throws {
        let pixelWidth = CGFloat(cgImage.width)
        let pixelHeight = CGFloat(cgImage.height)
        guard pixelWidth > 0, pixelHeight > 0 else {
            throw QuickActionError.operationFailed("Image '\(label)' has invalid dimensions.")
        }

        let targetEnvelope = pixelWidth >= pixelHeight ? maxLandscapePageSize : maxPortraitPageSize
        let scale = min(1.0, min(targetEnvelope.width / pixelWidth, targetEnvelope.height / pixelHeight))
        let pageSize = CGSize(
            width: max(1, (pixelWidth * scale).rounded()),
            height: max(1, (pixelHeight * scale).rounded())
        )

        // Preserve full pixel resolution inside an NSBitmapImageRep sized cleanly to PDF points.
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = pageSize
        let nsImage = NSImage(size: pageSize)
        nsImage.addRepresentation(rep)

        guard let page = PDFPage(image: nsImage) else {
            throw QuickActionError.operationFailed("Could not create PDF page from '\(label)'.")
        }
        destination.insert(page, at: destination.pageCount)
    }
}
