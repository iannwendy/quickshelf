import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ImageProcessingAction {
    // MARK: - Resize

    public static func resize(
        items: [ShelfItem],
        options: ImageResizeOptions
    ) async throws -> QuickActionResult {
        try await runOffMain {
            let fm = FileManager.default
            let inputs = try collectEligibleInputs(from: items, fileManager: fm)
            let destDir = try QuickActionHelpers.defaultOutputDirectory(
                for: items,
                explicit: options.outputDirectory,
                fileManager: fm
            )
            let supportedDestinations = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])

            var outputURLs: [URL] = []
            var reservedNames: Set<String> = []

            for input in inputs {
                try Task.checkCancellation()
                let source = try openImageSource(for: input)
                let (orientedWidth, orientedHeight, sourceProps) = readImageMetrics(from: source)
                guard orientedWidth > 0, orientedHeight > 0 else {
                    throw QuickActionError.operationFailed("Image '\(input.label)' has invalid dimensions.")
                }

                let targetMax = resolveTargetMaxDimension(
                    orientedWidth: orientedWidth,
                    orientedHeight: orientedHeight,
                    options: options
                )
                let nativeMax = max(orientedWidth, orientedHeight)

                let finalImage: CGImage
                if targetMax <= nativeMax {
                    guard let decoded = QuickActionHelpers.decodeOrientedCGImage(
                        from: source,
                        maxPixelDimension: targetMax
                    ) else {
                        throw QuickActionError.operationFailed("Failed to decode image '\(input.label)'.")
                    }
                    finalImage = decoded.image
                } else {
                    // Explicit upscale path when `options.allowUpscale == true`.
                    guard let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
                        throw QuickActionError.operationFailed("Failed to decode image '\(input.label)'.")
                    }
                    let scale = Double(targetMax) / Double(nativeMax)
                    let targetW = max(1, Int((Double(decoded.image.width) * scale).rounded()))
                    let targetH = max(1, Int((Double(decoded.image.height) * scale).rounded()))
                    finalImage = try redrawImage(decoded.image, width: targetW, height: targetH, flattenAlphaToWhite: false)
                }

                let outputFormat = preferredOutputFormat(
                    for: source,
                    fallbackExtension: input.sourceExtension,
                    supportedDestinations: supportedDestinations
                )
                let suffix = resizeSuffix(for: options, targetMax: max(finalImage.width, finalImage.height))
                let outputURL = QuickActionHelpers.uniqueOutputURL(
                    in: destDir,
                    baseName: "\(input.baseName)_\(suffix)",
                    fileExtension: outputFormat.fileExtension,
                    reservedLowercasedNames: &reservedNames,
                    fileManager: fm
                )

                try encodeImage(
                    finalImage,
                    to: outputURL,
                    format: outputFormat,
                    quality: 0.90,
                    sourceProperties: sourceProps,
                    stripMetadata: false
                )
                outputURLs.append(outputURL)
            }

            let countLabel = outputURLs.count == 1 ? "1 image" : "\(outputURLs.count) images"
            return QuickActionResult(title: "Resized \(countLabel)", outputURLs: outputURLs)
        }
    }

    // MARK: - Convert

    public static func convert(
        items: [ShelfItem],
        to format: ImageConvertFormat,
        quality: Double = 0.85,
        outputDirectory: URL? = nil
    ) async throws -> QuickActionResult {
        try await runOffMain {
            let supported = ImageConvertFormat.supportedFormats()
            guard supported.contains(format) else {
                throw QuickActionError.unsupportedFormat(
                    "Encoding \(format.displayName) is not supported on this macOS version."
                )
            }

            let fm = FileManager.default
            let inputs = try collectEligibleInputs(from: items, fileManager: fm)
            let destDir = try QuickActionHelpers.defaultOutputDirectory(
                for: items,
                explicit: outputDirectory,
                fileManager: fm
            )

            let clampedQuality = min(max(quality, 0.05), 1.0)
            var outputURLs: [URL] = []
            var reservedNames: Set<String> = []

            for input in inputs {
                try Task.checkCancellation()
                let source = try openImageSource(for: input)
                guard let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
                    throw QuickActionError.operationFailed("Could not decode image '\(input.label)'.")
                }

                let outputURL = QuickActionHelpers.uniqueOutputURL(
                    in: destDir,
                    baseName: input.baseName,
                    fileExtension: format.fileExtension,
                    reservedLowercasedNames: &reservedNames,
                    fileManager: fm
                )

                try encodeImage(
                    decoded.image,
                    to: outputURL,
                    format: format,
                    quality: clampedQuality,
                    sourceProperties: decoded.sourceProperties,
                    stripMetadata: false
                )
                outputURLs.append(outputURL)
            }

            let countLabel = outputURLs.count == 1 ? "1 image" : "\(outputURLs.count) images"
            return QuickActionResult(
                title: "Converted \(countLabel) to \(format.displayName)",
                outputURLs: outputURLs
            )
        }
    }

    // MARK: - Compress

    public static func compress(
        items: [ShelfItem],
        options: ImageCompressOptions = ImageCompressOptions()
    ) async throws -> QuickActionResult {
        try await runOffMain {
            let fm = FileManager.default
            let inputs = try collectEligibleInputs(from: items, fileManager: fm)
            let destDir = try QuickActionHelpers.defaultOutputDirectory(
                for: items,
                explicit: options.outputDirectory,
                fileManager: fm
            )
            let supportedDestinations = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
            let clampedQuality = min(max(options.quality, 0.05), 1.0)

            var outputURLs: [URL] = []
            var reservedNames: Set<String> = []
            var totalOriginalBytes: Int64 = 0
            var totalCompressedBytes: Int64 = 0

            for input in inputs {
                try Task.checkCancellation()
                let source = try openImageSource(for: input)
                guard let decoded = QuickActionHelpers.decodeOrientedCGImage(from: source) else {
                    throw QuickActionError.operationFailed("Could not decode image '\(input.label)'.")
                }

                totalOriginalBytes += input.originalByteSize

                let sourceUTType = CGImageSourceGetType(source) as String?
                let targetFormat = compressionTargetFormat(
                    sourceUTType: sourceUTType,
                    cgImage: decoded.image,
                    supportedDestinations: supportedDestinations
                )

                let outputURL = QuickActionHelpers.uniqueOutputURL(
                    in: destDir,
                    baseName: "\(input.baseName)_compressed",
                    fileExtension: targetFormat.fileExtension,
                    reservedLowercasedNames: &reservedNames,
                    fileManager: fm
                )

                try encodeImage(
                    decoded.image,
                    to: outputURL,
                    format: targetFormat,
                    quality: clampedQuality,
                    sourceProperties: decoded.sourceProperties,
                    stripMetadata: options.stripMetadata
                )

                if let attrs = try? fm.attributesOfItem(atPath: outputURL.path),
                   let sizeNum = attrs[.size] as? NSNumber {
                    totalCompressedBytes += sizeNum.int64Value
                }
                outputURLs.append(outputURL)
            }

            let countLabel = outputURLs.count == 1 ? "1 image" : "\(outputURLs.count) images"
            let originalFormatted = QuickActionHelpers.formatByteCount(totalOriginalBytes)
            let compressedFormatted = QuickActionHelpers.formatByteCount(totalCompressedBytes)

            let title: String
            let savingsDescription: String
            if totalOriginalBytes > 0 && totalCompressedBytes < totalOriginalBytes {
                let savedPercent = Int(
                    ((Double(totalOriginalBytes - totalCompressedBytes) / Double(totalOriginalBytes)) * 100.0).rounded()
                )
                title = "Compressed \(countLabel) · Saved \(savedPercent)%"
                savingsDescription = "Saved \(savedPercent)% (\(originalFormatted) → \(compressedFormatted))"
            } else {
                title = "Compressed \(countLabel)"
                savingsDescription = "\(originalFormatted) → \(compressedFormatted)"
            }

            return QuickActionResult(
                title: title,
                outputURLs: outputURLs,
                savingsDescription: savingsDescription
            )
        }
    }

    // MARK: - Private Helpers

    private enum ImageInputSource {
        case file(URL)
        case data(Data)
    }

    private struct EligibleImageInput {
        let source: ImageInputSource
        let baseName: String
        let sourceExtension: String
        let label: String
        let originalByteSize: Int64
    }

    private static func runOffMain<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .userInitiated) { () throws -> T in
            try Task.checkCancellation()
            return try operation()
        }
        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            throw QuickActionError.cancelled
        }
    }

    private static func collectEligibleInputs(
        from items: [ShelfItem],
        fileManager: FileManager
    ) throws -> [EligibleImageInput] {
        var result: [EligibleImageInput] = []

        for item in items {
            switch item.payload {
            case .file(let payload):
                let url = payload.url.standardizedFileURL
                guard QuickActionHelpers.isImageURL(url) else { continue }
                try QuickActionHelpers.validateReadableFile(at: url, fileManager: fileManager)
                let attrs = try? fileManager.attributesOfItem(atPath: url.path)
                let byteSize = (attrs?[.size] as? NSNumber)?.int64Value ?? payload.fileSizeBytes ?? 0
                let parts = QuickActionHelpers.splitFileName(url.lastPathComponent, isPlainDirectory: false)
                result.append(
                    EligibleImageInput(
                        source: .file(url),
                        baseName: QuickActionHelpers.sanitizeBaseName(parts.stem, fallback: "Image"),
                        sourceExtension: url.pathExtension.lowercased(),
                        label: url.lastPathComponent,
                        originalByteSize: byteSize
                    )
                )

            case .image(let payload):
                let parts = QuickActionHelpers.splitFileName(payload.suggestedFileName, isPlainDirectory: false)
                result.append(
                    EligibleImageInput(
                        source: .data(payload.pngData),
                        baseName: QuickActionHelpers.sanitizeBaseName(parts.stem, fallback: "Image"),
                        sourceExtension: "png",
                        label: payload.suggestedFileName,
                        originalByteSize: Int64(payload.pngData.count)
                    )
                )

            case .text, .url:
                continue
            }
        }

        guard !result.isEmpty else {
            throw QuickActionError.noEligibleItems("No image items found.")
        }
        return result
    }

    private static func openImageSource(for input: EligibleImageInput) throws -> CGImageSource {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        switch input.source {
        case .file(let url):
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary) else {
                throw QuickActionError.operationFailed("Could not open image '\(input.label)'.")
            }
            return source
        case .data(let data):
            guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
                throw QuickActionError.operationFailed("Could not open image '\(input.label)'.")
            }
            return source
        }
    }

    private static func readImageMetrics(from source: CGImageSource) -> (Int, Int, [CFString: Any]) {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let props = (CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any]) ?? [:]
        let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swaps = (5...8).contains(orientation)
        return (swaps ? rawH : rawW, swaps ? rawW : rawH, props)
    }

    private static func resolveTargetMaxDimension(
        orientedWidth: Int,
        orientedHeight: Int,
        options: ImageResizeOptions
    ) -> Int {
        let nativeMax = max(orientedWidth, orientedHeight)
        var target: Int

        if let maxDim = options.maxPixelDimension, maxDim > 0 {
            target = maxDim
        } else if let factor = options.scaleFactor, factor > 0 {
            target = max(1, Int((Double(nativeMax) * factor).rounded()))
        } else if let preset = options.preset {
            switch preset {
            case .percent50:
                target = max(1, Int((Double(nativeMax) * 0.5).rounded()))
            case .percent25:
                target = max(1, Int((Double(nativeMax) * 0.25).rounded()))
            case .max1920:
                target = 1920
            case .max1280:
                target = 1280
            case .max800:
                target = 800
            }
        } else {
            target = nativeMax
        }

        if !options.allowUpscale {
            target = min(target, nativeMax)
        }
        return max(1, target)
    }

    private static func resizeSuffix(for options: ImageResizeOptions, targetMax: Int) -> String {
        if let maxDim = options.maxPixelDimension, maxDim > 0 {
            return "\(targetMax)px"
        }
        if let factor = options.scaleFactor, factor > 0 {
            return "\(Int((factor * 100.0).rounded()))pct"
        }
        if let preset = options.preset {
            switch preset {
            case .percent50:
                return "50pct"
            case .percent25:
                return "25pct"
            case .max1920:
                return "1920px"
            case .max1280:
                return "1280px"
            case .max800:
                return "800px"
            }
        }
        return "\(targetMax)px"
    }

    private static func preferredOutputFormat(
        for source: CGImageSource,
        fallbackExtension: String,
        supportedDestinations: Set<String>
    ) -> ImageConvertFormat {
        if let sourceType = CGImageSourceGetType(source) as String? {
            for candidate in ImageConvertFormat.allCases {
                if candidate.utTypeIdentifier == sourceType && supportedDestinations.contains(candidate.utTypeIdentifier) {
                    return candidate
                }
            }
        }
        switch fallbackExtension {
        case "jpg", "jpeg":
            return .jpeg
        case "heic" where supportedDestinations.contains(ImageConvertFormat.heic.utTypeIdentifier),
             "heif" where supportedDestinations.contains(ImageConvertFormat.heic.utTypeIdentifier):
            return .heic
        case "tif", "tiff":
            return .tiff
        case "webp" where supportedDestinations.contains(ImageConvertFormat.webp.utTypeIdentifier):
            return .webp
        default:
            return .png
        }
    }

    private static func compressionTargetFormat(
        sourceUTType: String?,
        cgImage: CGImage,
        supportedDestinations: Set<String>
    ) -> ImageConvertFormat {
        if sourceUTType == ImageConvertFormat.heic.utTypeIdentifier,
           supportedDestinations.contains(ImageConvertFormat.heic.utTypeIdentifier) {
            return .heic
        }
        if sourceUTType == ImageConvertFormat.jpeg.utTypeIdentifier {
            return .jpeg
        }
        if hasAlphaChannel(cgImage) {
            if supportedDestinations.contains(ImageConvertFormat.heic.utTypeIdentifier) {
                return .heic
            }
            return .png
        }
        return .jpeg
    }

    private static func hasAlphaChannel(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            return true
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        @unknown default:
            return false
        }
    }

    /// Selects a valid bitmap output color space preserving Display P3, sRGB, or custom ICC profiles.
    private static func outputColorSpace(for sourceSpace: CGColorSpace?) -> CGColorSpace {
        if let sourceSpace,
           sourceSpace.supportsOutput,
           sourceSpace.model == .rgb || sourceSpace.model == .monochrome {
            return sourceSpace
        }
        return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    private static func redrawImage(
        _ image: CGImage,
        width: Int,
        height: Int,
        flattenAlphaToWhite: Bool
    ) throws -> CGImage {
        let colorSpace = outputColorSpace(for: image.colorSpace)
        let isMonochrome = colorSpace.model == .monochrome
        let alphaInfo: CGImageAlphaInfo
        if isMonochrome {
            alphaInfo = .none
        } else if flattenAlphaToWhite {
            alphaInfo = .noneSkipLast
        } else {
            alphaInfo = .premultipliedLast
        }

        let bitmapInfo = CGBitmapInfo(rawValue: alphaInfo.rawValue)
        let bitsPerComponent = 8

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: bitsPerComponent,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            throw QuickActionError.operationFailed("Could not allocate graphics context for image processing.")
        }

        context.interpolationQuality = .high
        let rect = CGRect(x: 0, y: 0, width: width, height: height)

        if flattenAlphaToWhite {
            let whiteComponents: [CGFloat] = isMonochrome ? [1.0, 1.0] : [1.0, 1.0, 1.0, 1.0]
            if let white = CGColor(colorSpace: colorSpace, components: whiteComponents) {
                context.setFillColor(white)
                context.fill(rect)
            }
        }

        context.draw(image, in: rect)

        guard let rendered = context.makeImage() else {
            throw QuickActionError.operationFailed("Failed to render processed image.")
        }
        return rendered
    }

    private static func encodeImage(
        _ image: CGImage,
        to url: URL,
        format: ImageConvertFormat,
        quality: Double,
        sourceProperties: [CFString: Any],
        stripMetadata: Bool
    ) throws {
        // JPEG does not support transparency; composite alpha onto an opaque white matte while
        // preserving Display P3 / sRGB / ICC color space.
        let imageToEncode: CGImage
        if format == .jpeg && hasAlphaChannel(image) {
            imageToEncode = try redrawImage(
                image,
                width: image.width,
                height: image.height,
                flattenAlphaToWhite: true
            )
        } else {
            imageToEncode = image
        }

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            format.utTypeIdentifier as CFString,
            1,
            nil
        ) else {
            throw QuickActionError.unsupportedFormat(
                "Unable to create image destination for \(format.displayName)."
            )
        }

        var destinationProps: [CFString: Any] = [:]
        if !stripMetadata {
            // Copy safe portable metadata (DPI, EXIF, GPS, IPTC, TIFF with orientation reset to 1)
            // without leaking format-specific keys (e.g., PNG alpha flags into JPEG).
            // The embedded ICC / Display P3 profile is carried directly on `imageToEncode.colorSpace`.
            let portableKeys: [CFString] = [
                kCGImagePropertyDPIWidth,
                kCGImagePropertyDPIHeight,
                kCGImagePropertyExifDictionary,
                kCGImagePropertyGPSDictionary,
                kCGImagePropertyIPTCDictionary
            ]
            for key in portableKeys {
                if let value = sourceProperties[key] {
                    destinationProps[key] = value
                }
            }
            if var tiffDict = sourceProperties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiffDict[kCGImagePropertyTIFFOrientation] = 1
                destinationProps[kCGImagePropertyTIFFDictionary] = tiffDict
            }
        }

        destinationProps[kCGImagePropertyOrientation] = 1

        switch format {
        case .jpeg, .heic, .webp:
            destinationProps[kCGImageDestinationLossyCompressionQuality] = quality
        case .png, .tiff:
            break
        }

        CGImageDestinationAddImage(destination, imageToEncode, destinationProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw QuickActionError.operationFailed("Failed to finalize encoded image '\(url.lastPathComponent)'.")
        }
    }
}
