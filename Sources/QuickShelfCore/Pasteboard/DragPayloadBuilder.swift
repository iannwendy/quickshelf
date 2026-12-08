import AppKit
import Foundation
import UniformTypeIdentifiers

public enum DragOutPreparationResult: @unchecked Sendable {
    case ready(writers: [any NSPasteboardWriting], itemIDs: [ShelfItemID])
    case missingFiles(itemIDs: [ShelfItemID], missingURLs: [URL])
}

@MainActor
public final class QuickShelfImagePromiseProvider: NSFilePromiseProvider, @unchecked Sendable {
    public let pngData: Data
    public let suggestedFileName: String
    public let sourceShelfID: ShelfID?

    nonisolated public init(
        pngData: Data,
        suggestedFileName: String,
        sourceShelfID: ShelfID? = nil,
        delegate: any NSFilePromiseProviderDelegate
    ) {
        self.pngData = pngData
        self.suggestedFileName = suggestedFileName
        self.sourceShelfID = sourceShelfID
        super.init()
        self.fileType = UTType.png.identifier
        self.delegate = delegate
    }

    /// Includes `super.writableTypes(for: pasteboard)` plus `.png`, `.tiff`, and (if `sourceShelfID != nil`)
    /// `PasteboardReadOptions.internalSourceShelfType` on the same single writer object.
    nonisolated override public func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if !types.contains(.png) {
            types.append(.png)
        }
        if !types.contains(.tiff) {
            types.append(.tiff)
        }
        if sourceShelfID != nil, !types.contains(PasteboardReadOptions.internalSourceShelfType) {
            types.append(PasteboardReadOptions.internalSourceShelfType)
        }
        return types
    }

    /// Serves `pngData` for `.png`, `NSImage(data: pngData)?.tiffRepresentation` for `.tiff`,
    /// and `sourceShelfID?.uuidString` for `internalSourceShelfType`.
    nonisolated override public func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .png:
            return pngData
        case .tiff:
            return NSImage(data: pngData)?.tiffRepresentation
        case PasteboardReadOptions.internalSourceShelfType:
            return sourceShelfID?.uuidString
        default:
            return super.pasteboardPropertyList(forType: type)
        }
    }
}

public enum DragPayloadBuilder {
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    /// Validates availability (e.g., checks `fileManager.fileExists(atPath:)` for `.file` items)
    /// and builds **strictly 1 `NSPasteboardWriting` per `ShelfItem`** (never append a standalone
    /// metadata `NSPasteboardItem`, which would create a phantom extra item for Finder/external drops):
    /// - `.file`: `NSURL` (standardized file URL)
    /// - `.url`: `NSPasteboardItem` with `.URL`, `.string`, `public.url-name`, and `internalSourceShelfType`
    /// - `.image`: `QuickShelfImagePromiseProvider` (file promise + `.png`/`.tiff` + `internalSourceShelfType`)
    /// - `.text`: `NSPasteboardItem` with `.rtf` (optional), `.string`, and `internalSourceShelfType`
    ///
    /// Note: The accompanying `NSFilePromiseProviderDelegate` MUST implement
    /// `operationQueue(for:)` returning `OperationQueue.main` for Swift 6 `@MainActor` safety.
    public static func prepareDragOut(
        items: [ShelfItem],
        sourceShelfID: ShelfID,
        promiseDelegate: (any NSFilePromiseProviderDelegate)? = nil,
        fileManager: FileManager = .default
    ) -> DragOutPreparationResult {
        var missingIDs: [ShelfItemID] = []
        var missingURLs: [URL] = []

        for item in items {
            if case .file(let filePayload) = item.payload {
                if !fileManager.fileExists(atPath: filePayload.url.path) {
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
                let provider = QuickShelfImagePromiseProvider(
                    pngData: imagePayload.pngData,
                    suggestedFileName: imagePayload.suggestedFileName,
                    sourceShelfID: sourceShelfID,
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

private final class DefaultImagePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    static let shared = DefaultImagePromiseDelegate()

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        fileNameForType fileType: String
    ) -> String {
        if let provider = filePromiseProvider as? QuickShelfImagePromiseProvider {
            return provider.suggestedFileName
        }
        return "Image.png"
    }

    nonisolated func filePromiseProvider(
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
        OperationQueue.main
    }
}
