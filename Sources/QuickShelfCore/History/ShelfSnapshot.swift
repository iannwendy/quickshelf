import CryptoKit
import Foundation

public struct ShelfItemSnapshot: Codable, Sendable, Equatable {
    /// Maximum PNG data size stored inline inside JSON snapshots (4 MB).
    public static let maxEmbeddedImageBytes = 4 * 1024 * 1024

    public let kind: ShelfContentKind
    public let filePath: String?
    public let bookmarkData: Data?      // Regular macOS URL bookmark for rename/move resilience
    public let displayName: String?
    public let isDirectory: Bool
    public let plainText: String?
    public let rtfData: Data?
    public let urlString: String?
    public let urlTitle: String?
    public let pngData: Data?           // Capped at <= 4 MB per snapshot item to keep JSON fast & lean
    public let pixelWidth: Int?
    public let pixelHeight: Int?

    public init(
        kind: ShelfContentKind,
        filePath: String? = nil,
        bookmarkData: Data? = nil,
        displayName: String? = nil,
        isDirectory: Bool = false,
        plainText: String? = nil,
        rtfData: Data? = nil,
        urlString: String? = nil,
        urlTitle: String? = nil,
        pngData: Data? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        self.kind = kind
        self.filePath = filePath
        self.bookmarkData = bookmarkData
        self.displayName = displayName
        self.isDirectory = isDirectory
        self.plainText = plainText
        self.rtfData = rtfData
        self.urlString = urlString
        self.urlTitle = urlTitle
        if let pngData, pngData.count <= Self.maxEmbeddedImageBytes {
            self.pngData = pngData
        } else {
            self.pngData = nil
        }
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    public init(item: ShelfItem, includeBookmarks: Bool = true) {
        switch item.payload {
        case .file(let fp):
            let bookmark: Data?
            if includeBookmarks, ShelfStore.fileEntryExists(atPath: fp.url.path) {
                bookmark = try? fp.url.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } else {
                bookmark = nil
            }
            self.init(
                kind: .file,
                filePath: fp.url.path,
                bookmarkData: bookmark,
                displayName: fp.displayName,
                isDirectory: fp.isDirectory
            )

        case .text(let tp):
            self.init(
                kind: .text,
                plainText: tp.plainText,
                rtfData: tp.rtfData
            )

        case .url(let up):
            self.init(
                kind: .url,
                urlString: up.url.absoluteString,
                urlTitle: up.title
            )

        case .image(let ip):
            self.init(
                kind: .image,
                displayName: ip.suggestedFileName,
                pngData: ip.pngData,
                pixelWidth: ip.pixelWidth,
                pixelHeight: ip.pixelHeight
            )
        }
    }

    /// Reconstructs a live `ShelfItemPayload`, validating file existence and falling back to
    /// macOS bookmark resolution if a file was moved or renamed on the same volume.
    public func restorePayload(fileManager: FileManager = .default) -> ShelfItemPayload? {
        switch kind {
        case .file:
            if let filePath, ShelfStore.fileEntryExists(atPath: filePath, fileManager: fileManager) {
                let url = URL(fileURLWithPath: filePath, isDirectory: isDirectory)
                return .file(PasteboardCodec.makeFilePayload(url: url, fileManager: fileManager))
            }
            if let bookmarkData {
                var isStale = false
                if let resolvedURL = try? URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [.withoutUI, .withoutMounting],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                ), ShelfStore.fileEntryExists(atPath: resolvedURL.path, fileManager: fileManager) {
                    return .file(PasteboardCodec.makeFilePayload(url: resolvedURL, fileManager: fileManager))
                }
            }
            return nil

        case .url:
            guard let urlString, let url = URL(string: urlString) else {
                return nil
            }
            return .url(URLPayload(url: url, title: urlTitle))

        case .text:
            guard let plainText else {
                return nil
            }
            return .text(TextPayload(plainText: plainText, rtfData: rtfData))

        case .image:
            guard let pngData, !pngData.isEmpty else {
                return nil
            }
            return .image(
                ImagePayload(
                    pngData: pngData,
                    pixelWidth: max(1, pixelWidth ?? 1),
                    pixelHeight: max(1, pixelHeight ?? 1),
                    suggestedFileName: displayName ?? "Image.png"
                )
            )
        }
    }

    fileprivate var signatureComponent: String {
        switch kind {
        case .file:
            let normalized = filePath.map { FilePayload.canonicalDedupPath(for: URL(fileURLWithPath: $0)) } ?? ""
            return "file:\(normalized)"
        case .url:
            return "url:\(urlString ?? "")"
        case .text:
            let textHash = ShelfItemHash.hexString(from: SHA256.hash(data: Data((plainText ?? "").utf8)))
            let rtfHash = rtfData.map { ShelfItemHash.hexString(from: SHA256.hash(data: $0)) } ?? "none"
            return "text:\(textHash):\(rtfHash)"
        case .image:
            let imgHash = pngData.map { ShelfItemHash.hexString(from: SHA256.hash(data: $0)) } ?? (displayName ?? "empty")
            return "image:\(pngData?.count ?? 0):\(imgHash)"
        }
    }
}

public struct ShelfSnapshot: Identifiable, Codable, Sendable, Equatable {
    public let id: ShelfID
    public let title: String
    public let customName: String?
    public let color: ShelfColor
    public let isPinned: Bool
    public let savedAt: Date
    public let items: [ShelfItemSnapshot]
    public var contentSignature: String // Used to deduplicate identical recent shelves

    public init(
        id: ShelfID = UUID(),
        title: String,
        customName: String? = nil,
        color: ShelfColor = .neutral,
        isPinned: Bool = false,
        savedAt: Date = Date(),
        items: [ShelfItemSnapshot],
        contentSignature: String? = nil
    ) {
        self.id = id
        self.title = title
        self.customName = customName
        self.color = color
        self.isPinned = isPinned
        self.savedAt = savedAt
        self.items = items
        self.contentSignature = contentSignature ?? Self.computeSignature(for: items)
    }

    @MainActor
    public init(
        store: ShelfStore,
        itemsOverride: [ShelfItem]? = nil,
        savedAt: Date = Date(),
        includeBookmarks: Bool = true
    ) {
        let sourceItems = itemsOverride ?? store.items
        let snapshots = sourceItems.map { ShelfItemSnapshot(item: $0, includeBookmarks: includeBookmarks) }
        let title: String
        if let custom = store.customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            title = custom
        } else {
            title = ShelfItem.smartSummaryTitle(for: sourceItems)
        }
        self.init(
            id: store.id,
            title: title,
            customName: store.customName,
            color: store.color,
            isPinned: store.isPinned,
            savedAt: savedAt,
            items: snapshots
        )
    }

    public static func computeSignature(for items: [ShelfItemSnapshot]) -> String {
        var hasher = SHA256()
        for item in items {
            hasher.update(data: Data(item.signatureComponent.utf8))
            hasher.update(data: Data([0x1F]))
        }
        return ShelfItemHash.hexString(from: hasher.finalize())
    }
}
