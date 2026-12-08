import Foundation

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

    public init(url: URL, displayName: String, isDirectory: Bool, fileSizeBytes: Int64?) {
        if url.isFileURL {
            self.url = URL(fileURLWithPath: url.path, isDirectory: isDirectory)
        } else {
            self.url = url
        }
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.fileSizeBytes = fileSizeBytes
    }
}

public struct TextPayload: Sendable, Equatable {
    public let plainText: String
    public let rtfData: Data?

    public init(plainText: String, rtfData: Data? = nil) {
        self.plainText = plainText
        self.rtfData = rtfData
    }
}

public struct ImagePayload: Sendable, Equatable {
    public let pngData: Data
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let suggestedFileName: String

    public init(pngData: Data, pixelWidth: Int, pixelHeight: Int, suggestedFileName: String) {
        self.pngData = pngData
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.suggestedFileName = suggestedFileName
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

    /// Deterministic per-shelf deduplication key (standardized path for files,
    /// absoluteString for URLs, FNV-1a digest + length for text/images).
    public var contentKey: String {
        switch payload {
        case .file(let filePayload):
            return "file:\(filePayload.url.standardizedFileURL.path)"
        case .url(let urlPayload):
            return "url:\(urlPayload.url.absoluteString)"
        case .image(let imagePayload):
            let digest = Self.fnv1a64Hex(imagePayload.pngData)
            return "image:\(imagePayload.pngData.count):\(digest)"
        case .text(let textPayload):
            let textData = Data(textPayload.plainText.utf8)
            let textDigest = Self.fnv1a64Hex(textData)
            let rtfDigest = textPayload.rtfData.map { Self.fnv1a64Hex($0) } ?? "none"
            let rtfCount = textPayload.rtfData?.count ?? 0
            return "text:\(textData.count):\(textDigest):\(rtfCount):\(rtfDigest)"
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

    private static func fnv1a64Hex(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x00000100000001b3
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return String(format: "%016llx", hash)
    }
}
