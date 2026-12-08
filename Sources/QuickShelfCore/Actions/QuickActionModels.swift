import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum QuickActionError: LocalizedError, Sendable, Equatable {
    case noEligibleItems(String)
    case fileNotFound(URL)
    case iCloudNotDownloaded(URL)
    case encryptedPDF(URL)
    case unsupportedFormat(String)
    case operationFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .noEligibleItems(let message):
            return message
        case .fileNotFound(let url):
            return "File not found: \(url.lastPathComponent)"
        case .iCloudNotDownloaded(let url):
            return "Not downloaded from iCloud: \(url.lastPathComponent)"
        case .encryptedPDF(let url):
            return "PDF is password-protected: \(url.lastPathComponent)"
        case .unsupportedFormat(let message):
            return message
        case .operationFailed(let message):
            return message
        case .cancelled:
            return "Operation was cancelled."
        }
    }
}

public struct QuickActionResult: Sendable, Equatable {
    public let title: String
    public let outputURLs: [URL]
    public let copiedText: String?
    public let savingsDescription: String?

    public init(
        title: String,
        outputURLs: [URL] = [],
        copiedText: String? = nil,
        savingsDescription: String? = nil
    ) {
        self.title = title
        self.outputURLs = outputURLs
        self.copiedText = copiedText
        self.savingsDescription = savingsDescription
    }
}

public struct FileMetadata: Sendable, Equatable {
    public let byteSize: Int64?
    public let pixelWidth: Int?
    public let pixelHeight: Int?
    public let pdfPageCount: Int?
    public let localizedKind: String?
    public let formattedSummary: String

    public init(
        byteSize: Int64? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        pdfPageCount: Int? = nil,
        localizedKind: String? = nil,
        formattedSummary: String
    ) {
        self.byteSize = byteSize
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.pdfPageCount = pdfPageCount
        self.localizedKind = localizedKind
        self.formattedSummary = formattedSummary
    }
}

public enum ImageResizePreset: String, CaseIterable, Sendable, Equatable {
    case percent50
    case percent25
    case max1920
    case max1280
    case max800

    public var displayName: String {
        switch self {
        case .percent50:
            return "50%"
        case .percent25:
            return "25%"
        case .max1920:
            return "Max 1920px"
        case .max1280:
            return "Max 1280px"
        case .max800:
            return "Max 800px"
        }
    }
}

public struct ImageResizeOptions: Sendable, Equatable {
    public var preset: ImageResizePreset?
    public var maxPixelDimension: Int?
    public var scaleFactor: Double?
    public var allowUpscale: Bool
    public var outputDirectory: URL?

    public init(
        preset: ImageResizePreset? = .max1280,
        maxPixelDimension: Int? = nil,
        scaleFactor: Double? = nil,
        allowUpscale: Bool = false,
        outputDirectory: URL? = nil
    ) {
        self.preset = preset
        self.maxPixelDimension = maxPixelDimension
        self.scaleFactor = scaleFactor
        self.allowUpscale = allowUpscale
        self.outputDirectory = outputDirectory
    }
}

public enum ImageConvertFormat: String, CaseIterable, Sendable, Equatable {
    case jpeg
    case png
    case heic
    case tiff
    case webp

    public var fileExtension: String {
        switch self {
        case .jpeg:
            return "jpg"
        case .png:
            return "png"
        case .heic:
            return "heic"
        case .tiff:
            return "tiff"
        case .webp:
            return "webp"
        }
    }

    public var utTypeIdentifier: String {
        switch self {
        case .jpeg:
            return UTType.jpeg.identifier
        case .png:
            return UTType.png.identifier
        case .heic:
            return UTType.heic.identifier
        case .tiff:
            return UTType.tiff.identifier
        case .webp:
            return UTType.webP.identifier
        }
    }

    public var displayName: String {
        switch self {
        case .jpeg:
            return "JPEG"
        case .png:
            return "PNG"
        case .heic:
            return "HEIC"
        case .tiff:
            return "TIFF"
        case .webp:
            return "WebP"
        }
    }

    public static func supportedFormats() -> [ImageConvertFormat] {
        let supported = Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
        return Self.allCases.filter { supported.contains($0.utTypeIdentifier) }
    }
}

public struct ImageCompressOptions: Sendable, Equatable {
    public var quality: Double
    public var stripMetadata: Bool
    public var outputDirectory: URL?

    public init(
        quality: Double = 0.72,
        stripMetadata: Bool = true,
        outputDirectory: URL? = nil
    ) {
        self.quality = quality
        self.stripMetadata = stripMetadata
        self.outputDirectory = outputDirectory
    }
}

public enum BatchRenameRule: Sendable, Equatable {
    case addPrefix(String)
    case addSuffix(String)
    case findAndReplace(find: String, replace: String, caseSensitive: Bool)
    case sequential(baseName: String, startIndex: Int, zeroPadWidth: Int)
}

public struct BatchRenamePreviewRow: Sendable, Equatable {
    public let itemID: ShelfItemID
    public let originalURL: URL
    public let proposedURL: URL
    public let hasConflict: Bool

    public init(
        itemID: ShelfItemID,
        originalURL: URL,
        proposedURL: URL,
        hasConflict: Bool
    ) {
        self.itemID = itemID
        self.originalURL = originalURL
        self.proposedURL = proposedURL
        self.hasConflict = hasConflict
    }
}

public struct OCRExtractionResult: Sendable, Equatable {
    public let combinedText: String
    public let processedCount: Int
    public let emptyCount: Int

    public init(combinedText: String, processedCount: Int, emptyCount: Int) {
        self.combinedText = combinedText
        self.processedCount = processedCount
        self.emptyCount = emptyCount
    }
}

public struct OpenWithApp: Sendable, Equatable {
    public let bundleURL: URL
    public let displayName: String
    public let isDefault: Bool

    public init(bundleURL: URL, displayName: String, isDefault: Bool) {
        self.bundleURL = bundleURL
        self.displayName = displayName
        self.isDefault = isDefault
    }
}

// MARK: - Shared Internal Action Utilities

/// Explicit Sendable box for injecting a `FileManager` into background tasks (used by tests and default `.default`).
internal struct SendableFileManagerBox: @unchecked Sendable {
    let fileManager: FileManager

    init(_ fileManager: FileManager) {
        self.fileManager = fileManager
    }
}

internal enum QuickActionHelpers {
    static let maxFilenameUTF8Bytes = 200

    static var isTestOrHeadlessProcess: Bool {
        HeadlessRuntime.isHeadless()
    }

    static func fileExistsOrSymlink(at url: URL, fileManager: FileManager = .default) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        if fileManager.fileExists(atPath: path) {
            return true
        }
        return (try? fileManager.attributesOfItem(atPath: path)) != nil
    }

    static func isICloudPlaceholder(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let lastComponent = url.lastPathComponent
        if lastComponent.hasPrefix(".") && url.pathExtension.lowercased() == "icloud" {
            return true
        }
        if let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]),
           values.isUbiquitousItem == true,
           values.ubiquitousItemDownloadingStatus == .notDownloaded {
            return true
        }
        return false
    }

    static func isPackage(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) ?? false
    }

    static func isRegularDirectory(url: URL, fileManager: FileManager = .default) -> Bool {
        guard url.isFileURL else { return false }
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.standardizedFileURL.path, isDirectory: &isDir) else {
            return false
        }
        return isDir.boolValue && !isPackage(url: url)
    }

    static func validateReadableFile(at url: URL, fileManager: FileManager = .default) throws {
        if isICloudPlaceholder(url: url) {
            throw QuickActionError.iCloudNotDownloaded(url)
        }
        guard fileExistsOrSymlink(at: url, fileManager: fileManager) else {
            throw QuickActionError.fileNotFound(url)
        }
    }

    static func contentType(for url: URL) -> UTType? {
        if let resourceType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return resourceType
        }
        let ext = url.pathExtension
        guard !ext.isEmpty else { return nil }
        return UTType(filenameExtension: ext)
    }

    static func isImageURL(_ url: URL) -> Bool {
        guard url.isFileURL, !isRegularDirectory(url: url) else { return false }
        if let type = contentType(for: url) {
            if type.conforms(to: .pdf) {
                return false
            }
            if type.conforms(to: .image) {
                return true
            }
        }
        let ext = url.pathExtension.lowercased()
        let fallbackImageExtensions: Set<String> = [
            "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "webp", "bmp", "gif", "jp2"
        ]
        return fallbackImageExtensions.contains(ext)
    }

    static func isPDFURL(_ url: URL) -> Bool {
        guard url.isFileURL, !isRegularDirectory(url: url) else { return false }
        if url.pathExtension.lowercased() == "pdf" {
            return true
        }
        if let type = contentType(for: url), type.conforms(to: .pdf) {
            return true
        }
        return false
    }

    /// Strips forbidden filesystem characters (`/`, `:`, `\0`, control chars) while keeping Unicode/Vietnamese intact.
    static func stripForbiddenPathCharacters(_ raw: String) -> String {
        var result = String()
        result.reserveCapacity(raw.count)
        for scalar in raw.precomposedStringWithCanonicalMapping.unicodeScalars {
            let value = scalar.value
            if value == 0 || value < 0x20 || value == 0x7F {
                continue
            }
            if scalar == "/" || scalar == ":" {
                continue
            }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// Sanitizes a base filename (without extension), removing leading dots and capping UTF-8 byte length.
    static func sanitizeBaseName(
        _ raw: String,
        fallback: String = "Item",
        maxUTF8Bytes: Int = maxFilenameUTF8Bytes
    ) -> String {
        var cleaned = stripForbiddenPathCharacters(raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = fallback
        }

        return truncateUTF8(cleaned, maxBytes: max(16, maxUTF8Bytes))
    }

    static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var out = ""
        var usedBytes = 0
        for ch in value {
            let bytes = ch.utf8.count
            if usedBytes + bytes > maxBytes {
                break
            }
            out.append(ch)
            usedBytes += bytes
        }
        return out.isEmpty ? "Item" : out
    }

    /// Splits filename into (stem, extensionWithDot) while keeping dotfiles and plain directories intact.
    static func splitFileName(_ name: String, isPlainDirectory: Bool) -> (stem: String, extensionWithDot: String) {
        if isPlainDirectory {
            return (name, "")
        }
        guard let dotIndex = name.lastIndex(of: "."),
              dotIndex != name.startIndex,
              name.index(after: dotIndex) < name.endIndex else {
            return (name, "")
        }
        let stem = String(name[..<dotIndex])
        let extWithDot = String(name[dotIndex...])
        return (stem, extWithDot)
    }

    static func canonicalCaseInsensitiveKey(for url: URL) -> String {
        url.standardizedFileURL.path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func uniqueOutputURL(
        in directory: URL,
        baseName: String,
        fileExtension: String,
        reservedLowercasedNames: inout Set<String>,
        fileManager: FileManager = .default
    ) -> URL {
        let cleanExt = stripForbiddenPathCharacters(fileExtension)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
        let extWithDot = cleanExt.isEmpty ? "" : ".\(cleanExt)"
        let maxStemBytes = max(16, maxFilenameUTF8Bytes - extWithDot.utf8.count - 12)
        let cleanBase = sanitizeBaseName(baseName, fallback: "Item", maxUTF8Bytes: maxStemBytes)

        var counter = 1
        while true {
            let candidateName = counter == 1
                ? "\(cleanBase)\(extWithDot)"
                : "\(cleanBase) \(counter)\(extWithDot)"
            let key = candidateName.precomposedStringWithCanonicalMapping.lowercased()
            let candidateURL = directory.appendingPathComponent(candidateName, isDirectory: false)
            if !reservedLowercasedNames.contains(key) && !fileExistsOrSymlink(at: candidateURL, fileManager: fileManager) {
                reservedLowercasedNames.insert(key)
                return candidateURL
            }
            counter += 1
        }
    }

    static func uniqueOutputURL(
        in directory: URL,
        baseName: String,
        fileExtension: String,
        fileManager: FileManager = .default
    ) -> URL {
        var reserved: Set<String> = []
        return uniqueOutputURL(
            in: directory,
            baseName: baseName,
            fileExtension: fileExtension,
            reservedLowercasedNames: &reserved,
            fileManager: fileManager
        )
    }

    static func defaultOutputDirectory(
        for items: [ShelfItem],
        explicit: URL?,
        fileManager: FileManager = .default
    ) throws -> URL {
        if let explicit {
            try fileManager.createDirectory(at: explicit, withIntermediateDirectories: true)
            return explicit.standardizedFileURL
        }

        let fileParents: [URL] = items.compactMap { item in
            guard case .file(let payload) = item.payload else { return nil }
            return payload.url.standardizedFileURL.deletingLastPathComponent()
        }

        if let firstParent = fileParents.first {
            let firstKey = canonicalCaseInsensitiveKey(for: firstParent)
            let allShareParent = fileParents.allSatisfy { canonicalCaseInsensitiveKey(for: $0) == firstKey }
            if allShareParent && fileManager.isWritableFile(atPath: firstParent.path) {
                return firstParent
            }
        }

        if !isTestOrHeadlessProcess,
           let downloads = fileManager.urls(for: .downloadsDirectory, in: .userDomainMask).first,
           fileManager.isWritableFile(atPath: downloads.path) {
            return downloads
        }

        return fileManager.temporaryDirectory
    }

    static func formatByteCount(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Decodes an image from `CGImageSource` with EXIF orientation baked cleanly into the pixel buffer.
    static func decodeOrientedCGImage(
        from source: CGImageSource,
        maxPixelDimension: Int? = nil
    ) -> (image: CGImage, orientedWidth: Int, orientedHeight: Int, sourceProperties: [CFString: Any])? {
        let propsOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let rawProps = (CGImageSourceCopyPropertiesAtIndex(source, 0, propsOptions as CFDictionary) as? [CFString: Any]) ?? [:]

        let rawWidth = (rawProps[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let rawHeight = (rawProps[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let orientation = (rawProps[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let orientedWidth = swapsAxes ? rawHeight : rawWidth
        let orientedHeight = swapsAxes ? rawWidth : rawHeight
        let nativeMax = max(orientedWidth, orientedHeight)

        guard nativeMax > 0 else {
            // Fallback when properties omit dimensions (rare non-standard headers)
            guard let direct = CGImageSourceCreateImageAtIndex(source, 0, propsOptions as CFDictionary) else {
                return nil
            }
            return (direct, direct.width, direct.height, rawProps)
        }

        let requestedMax = max(1, maxPixelDimension ?? nativeMax)
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceThumbnailMaxPixelSize: min(requestedMax, nativeMax)
        ]

        if let oriented = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return (oriented, orientedWidth, orientedHeight, rawProps)
        }

        guard let direct = CGImageSourceCreateImageAtIndex(source, 0, propsOptions as CFDictionary) else {
            return nil
        }
        return (direct, direct.width, direct.height, rawProps)
    }
}
