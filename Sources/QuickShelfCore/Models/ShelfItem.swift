import CryptoKit
import Foundation
import UniformTypeIdentifiers

public typealias ShelfID = UUID
public typealias ShelfItemID = UUID

public enum ShelfContentKind: String, Sendable, Equatable, Codable {
    case file
    case text
    case image
    case url
}

public enum ShelfItemAvailability: Sendable, Equatable {
    case available
    case missing(reason: String)
}

public struct FilePayload: Sendable, Equatable {
    public let url: URL              // Always standardized file URL via URL(fileURLWithPath:)
    public let displayName: String
    public let isDirectory: Bool
    public let fileSizeBytes: Int64? // nil for directories or unreadable size
    public let isPackage: Bool
    public let isICloudPlaceholder: Bool
    public let isTemporaryManaged: Bool

    public init(
        url: URL,
        displayName: String,
        isDirectory: Bool,
        fileSizeBytes: Int64?,
        isPackage: Bool = false,
        isICloudPlaceholder: Bool = false,
        isTemporaryManaged: Bool = false
    ) {
        if url.isFileURL {
            self.url = Self.canonicalFileURL(from: url, isDirectory: isDirectory)
        } else {
            self.url = url
        }
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.fileSizeBytes = fileSizeBytes
        self.isPackage = isPackage
        self.isICloudPlaceholder = isICloudPlaceholder
        self.isTemporaryManaged = isTemporaryManaged
    }

    /// Resolves `file:///.file/id=...` Finder file-reference URLs into standard file path URLs.
    public static func canonicalFileURL(from url: URL, isDirectory: Bool? = nil) -> URL {
        guard url.isFileURL else { return url }
        let nsURL = url as NSURL
        let resolved: URL
        if nsURL.isFileReferenceURL() {
            resolved = nsURL.filePathURL ?? url.standardizedFileURL
        } else {
            resolved = url.standardizedFileURL
        }
        let path = resolved.path
        if let isDirectory {
            return URL(fileURLWithPath: path, isDirectory: isDirectory)
        }
        return URL(fileURLWithPath: path)
    }

    /// Produces an NFC-normalized canonical path suitable for deduplication across
    /// Finder file-reference URLs, `NSFilenamesPboardType` (NFD), and `/var` vs `/private/var`,
    /// without resolving the leaf entry itself (preserving distinct symlinks).
    public static func canonicalDedupPath(for url: URL) -> String {
        guard url.isFileURL else {
            return url.absoluteString.precomposedStringWithCanonicalMapping
        }
        let resolved = canonicalFileURL(from: url)
        let rawPath = resolved.path
        var normalizedPath: String
        if rawPath == "/" {
            normalizedPath = "/"
        } else {
            var trimmed = rawPath
            while trimmed.count > 1 && trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            let leafURL = URL(fileURLWithPath: trimmed)
            let parentResolved = leafURL.deletingLastPathComponent().resolvingSymlinksInPath()
            let leafName = leafURL.lastPathComponent
            if leafName.isEmpty || leafName == "/" {
                normalizedPath = parentResolved.path
            } else {
                normalizedPath = parentResolved.appendingPathComponent(leafName).path
            }
        }
        normalizedPath = normalizedPath.precomposedStringWithCanonicalMapping
        while normalizedPath.count > 1 && normalizedPath.hasSuffix("/") {
            normalizedPath.removeLast()
        }
        return normalizedPath
    }
}

public struct TextPayload: Sendable, Equatable {
    public let plainText: String
    public let rtfData: Data?
    public let contentHash: String

    public init(plainText: String, rtfData: Data? = nil) {
        self.plainText = plainText
        self.rtfData = rtfData
        var hasher = SHA256()
        hasher.update(data: Data(plainText.utf8))
        hasher.update(data: Data([0x00]))
        if let rtfData {
            hasher.update(data: Data([0x01]))
            hasher.update(data: rtfData)
        } else {
            hasher.update(data: Data([0x00]))
        }
        self.contentHash = ShelfItemHash.hexString(from: hasher.finalize())
    }
}

public struct ImagePayload: Sendable, Equatable {
    public let pngData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let suggestedFileName: String
    public let contentHash: String

    public init(pngData: Data, pixelWidth: Int, pixelHeight: Int, suggestedFileName: String) {
        self.pngData = pngData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.suggestedFileName = suggestedFileName
        self.contentHash = ShelfItemHash.hexString(from: SHA256.hash(data: pngData))
    }
}

public struct URLPayload: Sendable, Equatable {
    public let url: URL
    public let title: String?

    public init(url: URL, title: String? = nil) {
        self.url = url
        self.title = title
    }
}

public enum ShelfItemPayload: Sendable, Equatable {
    case file(FilePayload)
    case text(TextPayload)
    case image(ImagePayload)
    case url(URLPayload)
}

public struct ShelfItem: Identifiable, Sendable, Equatable {
    public let id: ShelfItemID
    public let payload: ShelfItemPayload
    public let addedAt: Date
    public var availability: ShelfItemAvailability

    public var kind: ShelfContentKind {
        switch payload {
        case .file:
            return .file
        case .text:
            return .text
        case .image:
            return .image
        case .url:
            return .url
        }
    }

    public var fileExtension: String? {
        switch payload {
        case .file(let filePayload):
            let ext = filePayload.url.pathExtension.lowercased()
            return ext.isEmpty ? nil : ext
        case .image(let imagePayload):
            let ext = URL(fileURLWithPath: imagePayload.suggestedFileName).pathExtension.lowercased()
            return ext.isEmpty ? "png" : ext
        case .text, .url:
            return nil
        }
    }

    public var isImageFile: Bool {
        switch payload {
        case .image:
            return true
        case .file(let filePayload):
            if filePayload.isDirectory && !filePayload.isPackage {
                return false
            }
            guard let ext = fileExtension else { return false }
            if let utType = UTType(filenameExtension: ext), utType.conforms(to: .image) {
                return true
            }
            return Self.fallbackImageExtensions.contains(ext)
        case .text, .url:
            return false
        }
    }

    public var isPDFFile: Bool {
        switch payload {
        case .file(let filePayload):
            if filePayload.isDirectory && !filePayload.isPackage {
                return false
            }
            guard let ext = fileExtension else { return false }
            if ext == "pdf" {
                return true
            }
            return UTType(filenameExtension: ext)?.conforms(to: .pdf) == true
        case .image, .text, .url:
            return false
        }
    }

    public var title: String {
        switch payload {
        case .file(let filePayload):
            return filePayload.displayName
        case .url(let urlPayload):
            if let rawTitle = urlPayload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawTitle.isEmpty {
                return rawTitle
            }
            return urlPayload.url.host ?? urlPayload.url.absoluteString
        case .image(let imagePayload):
            return imagePayload.suggestedFileName
        case .text(let textPayload):
            let firstNonEmptyLine = textPayload.plainText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            if let line = firstNonEmptyLine {
                if line.count > 60 {
                    return String(line.prefix(59)) + "…"
                }
                return line
            }
            return "Text"
        }
    }

    public var subtitle: String {
        switch payload {
        case .file(let filePayload):
            if filePayload.isICloudPlaceholder {
                return "Not downloaded from iCloud"
            }
            if filePayload.isPackage {
                if filePayload.url.pathExtension.lowercased() == "app" {
                    return "App"
                }
                if let ext = fileExtension,
                   let desc = UTType(filenameExtension: ext)?.localizedDescription,
                   !desc.isEmpty {
                    return desc
                }
                return "Package"
            }
            if filePayload.isDirectory {
                return "Folder"
            }
            if let bytes = filePayload.fileSizeBytes {
                return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            }
            return "File"
        case .url(let urlPayload):
            return urlPayload.url.absoluteString
        case .image(let imagePayload):
            return "\(imagePayload.pixelWidth) × \(imagePayload.pixelHeight) px"
        case .text(let textPayload):
            let charCount = textPayload.plainText.count
            if textPayload.rtfData != nil {
                return "Rich Text (\(charCount) chars)"
            }
            return "\(charCount) chars"
        }
    }

    /// O(1) deterministic per-shelf deduplication key using canonical NFC paths for files,
    /// absoluteString for URLs, and precomputed hardware-accelerated SHA256 hashes for text/images.
    public var contentKey: String {
        switch payload {
        case .file(let filePayload):
            return "file:\(FilePayload.canonicalDedupPath(for: filePayload.url))"
        case .url(let urlPayload):
            return "url:\(urlPayload.url.absoluteString)"
        case .image(let imagePayload):
            return "image:\(imagePayload.pngData.count):\(imagePayload.contentHash)"
        case .text(let textPayload):
            return "text:\(textPayload.plainText.utf8.count):\(textPayload.rtfData?.count ?? 0):\(textPayload.contentHash)"
        }
    }

    public init(
        id: ShelfItemID = UUID(),
        payload: ShelfItemPayload,
        addedAt: Date = Date(),
        availability: ShelfItemAvailability = .available
    ) {
        self.id = id
        self.payload = payload
        self.addedAt = addedAt
        self.availability = availability
    }

    /// Computes Dropover-style smart summary titles:
    /// - Empty: `"Drop Files Here"`
    /// - Single item: `item.title`
    /// - Multiple homogeneous items: `"4 Images"`, `"3 PDFs"`, `"2 Folders"`, `"5 Links"`, `"3 Text Snippets"`
    /// - Mixed items: `"6 Items"`
    public static func smartSummaryTitle(for items: [ShelfItem]) -> String {
        guard !items.isEmpty else {
            return "Drop Files Here"
        }
        if items.count == 1 {
            return items[0].title
        }
        let count = items.count
        if items.allSatisfy(\.isImageFile) {
            return "\(count) Images"
        }
        if items.allSatisfy(\.isPDFFile) {
            return "\(count) PDFs"
        }
        let allFolders = items.allSatisfy { item in
            if case .file(let filePayload) = item.payload {
                return filePayload.isDirectory && !filePayload.isPackage
            }
            return false
        }
        if allFolders {
            return "\(count) Folders"
        }
        if items.allSatisfy({ $0.kind == .url }) {
            return "\(count) Links"
        }
        if items.allSatisfy({ $0.kind == .text }) {
            return "\(count) Text Snippets"
        }
        return "\(count) Items"
    }

    private static let fallbackImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "webp", "gif", "bmp", "svg", "avif", "jp2"
    ]
}

internal enum ShelfItemHash {
    static func hexString(from digest: SHA256.Digest) -> String {
        var result = ""
        result.reserveCapacity(64)
        let hexDigits = Array("0123456789abcdef".utf8)
        for byte in digest {
            result.append(Character(UnicodeScalar(hexDigits[Int(byte >> 4)])))
            result.append(Character(UnicodeScalar(hexDigits[Int(byte & 0x0F)])))
        }
        return result
    }
}
