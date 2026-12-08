import AppKit
import Foundation
import UniformTypeIdentifiers

public enum DragOutPreparationResult: @unchecked Sendable {
    case ready(writers: [any NSPasteboardWriting], itemIDs: [ShelfItemID])
    case missingFiles(itemIDs: [ShelfItemID], missingURLs: [URL])
}

public final class QuickShelfImagePromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    public let pngData: Data
    public let suggestedFileName: String
    public let sourceShelfID: ShelfID?
    public let materializedFileURL: URL?

    public init(
        pngData: Data,
        suggestedFileName: String,
        sourceShelfID: ShelfID? = nil,
        materializedFileURL: URL? = nil,
        delegate: any NSFilePromiseProviderDelegate
    ) {
        self.pngData = pngData
        self.suggestedFileName = PasteboardCodec.sanitizeFileName(
            suggestedFileName,
            defaultBase: "Image",
            requiredExtension: "png"
        )
        self.sourceShelfID = sourceShelfID
        self.materializedFileURL = materializedFileURL
        super.init()
        self.fileType = UTType.png.identifier
        self.delegate = delegate
    }

    /// Includes `super.writableTypes(for: pasteboard)` plus `.png`, `.tiff`, optional `.fileURL`
    /// (for Chrome/Slack/Discord/Electron compatibility when materialized into `TempDragFileCache`),
    /// and `PasteboardReadOptions.internalSourceShelfType` on the same single writer object.
    override public func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if !types.contains(.png) {
            types.append(.png)
        }
        if !types.contains(.tiff) {
            types.append(.tiff)
        }
        if materializedFileURL != nil, !types.contains(.fileURL) {
            types.append(.fileURL)
        }
        if sourceShelfID != nil, !types.contains(PasteboardReadOptions.internalSourceShelfType) {
            types.append(PasteboardReadOptions.internalSourceShelfType)
        }
        return types
    }

    /// Serves `pngData` for `.png`, `NSImage(data: pngData)?.tiffRepresentation` for `.tiff`,
    /// `materializedFileURL?.absoluteString` for `.fileURL`, and `sourceShelfID?.uuidString`
    /// for `internalSourceShelfType`.
    override public func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .png:
            return pngData
        case .tiff:
            return NSImage(data: pngData)?.tiffRepresentation
        case .fileURL:
            return materializedFileURL?.absoluteString
        case PasteboardReadOptions.internalSourceShelfType:
            return sourceShelfID?.uuidString
        default:
            return super.pasteboardPropertyList(forType: type)
        }
    }
}

public enum DragPayloadBuilder {
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    /// Validates availability (symlink-safe via `ShelfStore.fileEntryExists` so broken symlinks do not
    /// falsely abort drag-out) and builds **strictly 1 `NSPasteboardWriting` per `ShelfItem`**:
    /// - `.file`: `NSURL` (standardized file URL)
    /// - `.url`: `NSPasteboardItem` with `.URL`, `.string`, `public.url-name`, and `internalSourceShelfType`
    /// - `.image`: `QuickShelfImagePromiseProvider` (file promise backed by off-main singleton delegate +
    ///   `.png`/`.tiff` + optional delayed-GC temp `.fileURL` + `internalSourceShelfType`)
    /// - `.text`: `NSPasteboardItem` with `.rtf` (optional), `.string`, and `internalSourceShelfType`
    public static func prepareDragOut(
        items: [ShelfItem],
        sourceShelfID: ShelfID,
        promiseDelegate: (any NSFilePromiseProviderDelegate)? = nil,
        fileManager: FileManager = .default,
        materializeVirtualFilesDirectory: URL? = nil
    ) -> DragOutPreparationResult {
        var missingIDs: [ShelfItemID] = []
        var missingURLs: [URL] = []

        for item in items {
            if case .file(let filePayload) = item.payload {
                if !ShelfStore.fileEntryExists(atPath: filePayload.url.path, fileManager: fileManager) {
                    missingIDs.append(item.id)
                    missingURLs.append(filePayload.url)
                }
            }
        }

        if !missingIDs.isEmpty {
            return .missingFiles(itemIDs: missingIDs, missingURLs: missingURLs)
        }

        var writers: [any NSPasteboardWriting] = []
        var itemIDs: [ShelfItemID] = []
        writers.reserveCapacity(items.count)
        itemIDs.reserveCapacity(items.count)

        let activePromiseDelegate = promiseDelegate ?? DefaultImagePromiseDelegate.shared

        for item in items {
            switch item.payload {
            case .file(let filePayload):
                let fileURL = URL(fileURLWithPath: filePayload.url.path, isDirectory: filePayload.isDirectory)
                writers.append(fileURL as NSURL)

            case .url(let urlPayload):
                let pbItem = NSPasteboardItem()
                let absolute = urlPayload.url.absoluteString
                pbItem.setString(absolute, forType: .URL)
                pbItem.setString(absolute, forType: .string)
                if let title = urlPayload.title, !title.isEmpty {
                    pbItem.setString(title, forType: urlNameType)
                }
                pbItem.setString(sourceShelfID.uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
                writers.append(pbItem)

            case .image(let imagePayload):
                let materializedURL: URL?
                if let materializeDir = materializeVirtualFilesDirectory {
                    materializedURL = try? TempDragFileCache.materializeSync(
                        pngData: imagePayload.pngData,
                        suggestedFileName: imagePayload.suggestedFileName,
                        in: materializeDir
                    )
                } else {
                    materializedURL = nil
                }
                let provider = QuickShelfImagePromiseProvider(
                    pngData: imagePayload.pngData,
                    suggestedFileName: imagePayload.suggestedFileName,
                    sourceShelfID: sourceShelfID,
                    materializedFileURL: materializedURL,
                    delegate: activePromiseDelegate
                )
                writers.append(provider)

            case .text(let textPayload):
                let pbItem = NSPasteboardItem()
                if let rtfData = textPayload.rtfData {
                    pbItem.setData(rtfData, forType: .rtf)
                }
                pbItem.setString(textPayload.plainText, forType: .string)
                pbItem.setString(sourceShelfID.uuidString, forType: PasteboardReadOptions.internalSourceShelfType)
                writers.append(pbItem)
            }

            itemIDs.append(item.id)
        }

        return .ready(writers: writers, itemIDs: itemIDs)
    }
}

/// Long-lived singleton promise delegate running strictly on a dedicated serial background
/// `OperationQueue` (NEVER `OperationQueue.main`!) so promised image drops succeed reliably
/// even after a shelf auto-closes and its views deallocate (P0-04).
private final class DefaultImagePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = DefaultImagePromiseDelegate()

    private let backgroundQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.quickshelf.image-promise-writer"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        if let provider = filePromiseProvider as? QuickShelfImagePromiseProvider {
            return PasteboardCodec.sanitizeFileName(
                provider.suggestedFileName,
                defaultBase: "Image",
                requiredExtension: "png"
            )
        }
        return "Image.png"
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        guard let provider = filePromiseProvider as? QuickShelfImagePromiseProvider else {
            completionHandler(nil)
            return
        }
        do {
            try provider.pngData.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        backgroundQueue
    }
}
