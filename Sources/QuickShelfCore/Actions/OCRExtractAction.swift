import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Vision

public enum OCRExtractAction {
    private static let maxPDFPagesToOCR = 10
    private static let maxRasterPixelDimension: CGFloat = 2400.0
    private static let preferredLanguages = ["vi-VN", "en-US"]

    /// Extracts text from shelf items (image files, virtual shelf images, and PDFs up to 10 pages) off `@MainActor`.
    public static func extractText(from items: [ShelfItem]) async throws -> OCRExtractionResult {
        guard !items.isEmpty else {
            throw QuickActionError.noEligibleItems("No image or PDF items found for OCR.")
        }

        let workTask = Task.detached(priority: .userInitiated) { () throws -> OCRExtractionResult in
            try Task.checkCancellation()
            let fm = FileManager.default

            var processedCount = 0
            var emptyCount = 0
            var extractedSegments: [String] = []

            for item in items {
                try Task.checkCancellation()

                switch item.payload {
                case .image(let imagePayload):
                    processedCount += 1
                    let text = try recognizeText(inImageData: imagePayload.pngData, label: imagePayload.suggestedFileName)
                    if text.isEmpty {
                        emptyCount += 1
                    } else {
                        extractedSegments.append(text)
                    }

                case .file(let filePayload):
                    let url = filePayload.url.standardizedFileURL
                    if QuickActionHelpers.isImageURL(url) {
                        processedCount += 1
                        try QuickActionHelpers.validateReadableFile(at: url, fileManager: fm)
                        let text = try recognizeText(inImageFileAt: url)
                        if text.isEmpty {
                            emptyCount += 1
                        } else {
                            extractedSegments.append(text)
                        }
                    } else if QuickActionHelpers.isPDFURL(url) {
                        processedCount += 1
                        try QuickActionHelpers.validateReadableFile(at: url, fileManager: fm)
                        let text = try recognizeText(inPDFFileAt: url)
                        if text.isEmpty {
                            emptyCount += 1
                        } else {
                            extractedSegments.append(text)
                        }
                    }

                case .text, .url:
                    continue
                }
            }

            guard processedCount > 0 else {
                throw QuickActionError.noEligibleItems("No image or PDF items found for OCR.")
            }

            return OCRExtractionResult(
                combinedText: extractedSegments.joined(separator: "\n\n"),
                processedCount: processedCount,
                emptyCount: emptyCount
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

    /// Convenience helper for extracting text directly from raw image `Data` off `@MainActor`.
    public static func extractText(fromImageData data: Data) async throws -> String {
        let workTask = Task.detached(priority: .userInitiated) { () throws -> String in
            try Task.checkCancellation()
            return try recognizeText(inImageData: data, label: "Image")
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

    /// Convenience helper for extracting text directly from an image or PDF file `URL` off `@MainActor`.
    public static func extractText(fromFileURL url: URL) async throws -> String {
        let workTask = Task.detached(priority: .userInitiated) { () throws -> String in
            try Task.checkCancellation()
            let standardized = url.standardizedFileURL
            try QuickActionHelpers.validateReadableFile(at: standardized)
            if QuickActionHelpers.isPDFURL(standardized) {
                return try recognizeText(inPDFFileAt: standardized)
            }
            if QuickActionHelpers.isImageURL(standardized) {
                return try recognizeText(inImageFileAt: standardized)
            }
            throw QuickActionError.unsupportedFormat("Unsupported OCR input: \(standardized.lastPathComponent)")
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

    // MARK: - Private Vision Pipelines

    private static func recognizeText(inImageData data: Data, label: String) throws -> String {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary),
              let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
            throw QuickActionError.operationFailed("Could not decode image '\(label)' for OCR.")
        }
        return try recognizeText(in: decoded.image)
    }

    private static func recognizeText(inImageFileAt url: URL) throws -> String {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
            throw QuickActionError.operationFailed("Could not decode image '\(url.lastPathComponent)' for OCR.")
        }
        return try recognizeText(in: decoded.image)
    }

    private static func recognizeText(inPDFFileAt url: URL) throws -> String {
        guard let document = PDFDocument(url: url) else {
            throw QuickActionError.operationFailed("Could not open PDF '\(url.lastPathComponent)' for OCR.")
        }
        if document.isLocked {
            throw QuickActionError.encryptedPDF(url)
        }
        if document.pageCount == 0 {
            if document.isEncrypted {
                throw QuickActionError.encryptedPDF(url)
            }
            return ""
        }

        let pagesToProcess = min(document.pageCount, maxPDFPagesToOCR)
        var pageTexts: [String] = []

        for pageIndex in 0..<pagesToProcess {
            try Task.checkCancellation()
            guard let page = document.page(at: pageIndex),
                  let rasterized = rasterizePDFPage(page) else {
                continue
            }
            let text = try recognizeText(in: rasterized)
            if !text.isEmpty {
                pageTexts.append(text)
            }
        }

        return pageTexts.joined(separator: "\n\n")
    }

    private static func rasterizePDFPage(_ page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }

        let baseScale: CGFloat = 2.0
        let maxSide = max(bounds.width, bounds.height)
        let clampedScale = min(baseScale, maxRasterPixelDimension / maxSide)
        let width = max(1, Int((bounds.width * clampedScale).rounded()))
        let height = max(1, Int((bounds.height * clampedScale).rounded()))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return nil
        }

        context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.saveGState()
        context.scaleBy(x: clampedScale, y: clampedScale)
        context.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
        page.draw(with: .mediaBox, to: context)
        context.restoreGState()

        return context.makeImage()
    }

    private static func recognizeText(in cgImage: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        // Configure preferred languages (Vietnamese + English) with graceful fallback if a pack isn't supported.
        if let supportedLanguages = try? request.supportedRecognitionLanguages(), !supportedLanguages.isEmpty {
            let supportedSet = Set(supportedLanguages)
            let availablePreferred = preferredLanguages.filter { supportedSet.contains($0) }
            if !availablePreferred.isEmpty {
                request.recognitionLanguages = availablePreferred
            }
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            // Retry with default language configuration if a language-pack runtime error occurred.
            let fallbackRequest = VNRecognizeTextRequest()
            fallbackRequest.recognitionLevel = .accurate
            fallbackRequest.usesLanguageCorrection = true
            fallbackRequest.automaticallyDetectsLanguage = true
            let fallbackHandler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try fallbackHandler.perform([fallbackRequest])
                return extractLines(from: fallbackRequest.results)
            } catch {
                throw QuickActionError.operationFailed("Text recognition failed: \(error.localizedDescription)")
            }
        }

        return extractLines(from: request.results)
    }

    private static func extractLines(from observations: [VNRecognizedTextObservation]?) -> String {
        guard let observations, !observations.isEmpty else { return "" }
        let lines = observations.compactMap { observation -> String? in
            guard let candidate = observation.topCandidates(1).first?.string else { return nil }
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return lines.joined(separator: "\n")
    }
}
