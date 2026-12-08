import AppKit
import Foundation
import UniformTypeIdentifiers

public enum PasteboardReadOptions: Sendable {
    public static let internalSourceShelfType = NSPasteboard.PasteboardType("com.quickshelf.internal-source-shelf")
    public static let internalItemIDsType = NSPasteboard.PasteboardType("com.quickshelf.internal-item-ids")
}

public enum PasteboardCodec {
    private static let filenamesPboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let webURLsWithTitlesType = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    /// Extracts payloads in priority order:
    /// 1. File URLs (`isFileURL == true`, fallback `NSFilenamesPboardType`) -> `.file`
    /// 2. Web/non-file URLs (`NSURL` / `.URL` / `WebURLsWithTitlesPboardType`) -> `.url`
    /// 3. Images (`NSImage` / `.png` / `.tiff`) -> `.image`
    /// 4. Rich/Plain Text (`.rtf` / `.string`; single strict http/https URL string promotes to `.url`) -> `.text`
    public static func readPayloads(
        from pasteboard: NSPasteboard,
        fileManager: FileManager = .default
    ) -> [ShelfItemPayload] {
        let filePayloads = readFilePayloads(from: pasteboard, fileManager: fileManager)
        if !filePayloads.isEmpty {
            return filePayloads.map { .file($0) }
        }

        let urlPayloads = readURLPayloads(from: pasteboard)
        if !urlPayloads.isEmpty {
            return urlPayloads.map { .url($0) }
        }

        let imagePayloads = readImagePayloads(from: pasteboard)
        if !imagePayloads.isEmpty {
            return imagePayloads.map { .image($0) }
        }

        return readTextOrPromotedURLPayloads(from: pasteboard)
    }

    /// Inspects `internalSourceShelfType` if present (used to reject self-drops on the same shelf).
    public static func readSourceShelfID(from pasteboard: NSPasteboard) -> ShelfID? {
        if let raw = pasteboard.string(forType: PasteboardReadOptions.internalSourceShelfType),
           let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return id
        }
        for item in pasteboard.pasteboardItems ?? [] {
            if let raw = item.string(forType: PasteboardReadOptions.internalSourceShelfType),
               let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return id
            }
        }
        return nil
    }

    // MARK: - Priority 1: File URLs

    private static func readFilePayloads(
        from pasteboard: NSPasteboard,
        fileManager: FileManager
    ) -> [FilePayload] {
        var paths: [String] = []
        var seenPaths = Set<String>()

        func appendPath(_ rawPath: String) {
            guard !rawPath.isEmpty else { return }
            if seenPaths.insert(rawPath).inserted {
                paths.append(rawPath)
            }
        }

        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for url in urls where url.isFileURL {
                appendPath(url.path)
            }
        }

        for item in pasteboard.pasteboardItems ?? [] {
            if let urlString = item.string(forType: .fileURL),
               let url = URL(string: urlString),
               url.isFileURL {
                appendPath(url.path)
            }
            if let filenames = item.propertyList(forType: filenamesPboardType) as? [String] {
                for path in filenames {
                    appendPath(path)
                }
            }
        }

        if let filenames = pasteboard.propertyList(forType: filenamesPboardType) as? [String] {
            for path in filenames {
                appendPath(path)
            }
        }

        return paths.map { makeFilePayload(path: $0, fileManager: fileManager) }
    }

    private static func makeFilePayload(path: String, fileManager: FileManager) -> FilePayload {
        var isDirObjC: ObjCBool = false
        let exists = fileManager.fileExists(atPath: path, isDirectory: &isDirObjC)

        var isDirectory = isDirObjC.boolValue
        var fileSizeBytes: Int64?

        if let attrs = try? fileManager.attributesOfItem(atPath: path) {
            let fileType = attrs[.type] as? FileAttributeType
            if fileType == .typeSymbolicLink {
                isDirectory = exists ? isDirObjC.boolValue : false
                fileSizeBytes = (attrs[.size] as? NSNumber)?.int64Value
            } else if isDirectory {
                fileSizeBytes = nil
            } else {
                fileSizeBytes = (attrs[.size] as? NSNumber)?.int64Value
            }
        } else if !exists {
            isDirectory = false
            fileSizeBytes = nil
        }

        let fileURL = URL(fileURLWithPath: path, isDirectory: isDirectory)
        let displayName = fileURL.lastPathComponent.isEmpty ? path : fileURL.lastPathComponent

        return FilePayload(
            url: fileURL,
            displayName: displayName,
            isDirectory: isDirectory,
            fileSizeBytes: fileSizeBytes
        )
    }

    // MARK: - Priority 2: Web / Non-file URLs

    private static func readURLPayloads(from pasteboard: NSPasteboard) -> [URLPayload] {
        var payloads: [URLPayload] = []
        var seenAbsoluteStrings = Set<String>()

        func appendURL(_ url: URL, title: String?) {
            guard !url.isFileURL,
                  let scheme = url.scheme,
                  !scheme.isEmpty else {
                return
            }
            let key = url.absoluteString
            guard seenAbsoluteStrings.insert(key).inserted else {
                return
            }
            let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            payloads.append(URLPayload(url: url, title: (cleanTitle?.isEmpty == false) ? cleanTitle : nil))
        }

        // Check WebURLsWithTitlesPboardType first (carries matched URL + title arrays)
        if let webList = pasteboard.propertyList(forType: webURLsWithTitlesType) as? [Any],
           webList.count >= 1,
           let urlStrings = webList[0] as? [String] {
            let titles = (webList.count >= 2 ? (webList[1] as? [String]) : nil) ?? []
            for (idx, urlStr) in urlStrings.enumerated() {
                if let url = URL(string: urlStr) {
                    let title = idx < titles.count ? titles[idx] : nil
                    appendURL(url, title: title)
                }
            }
        }

        // Check per-item .URL + public.url-name
        for item in pasteboard.pasteboardItems ?? [] {
            if let urlStr = item.string(forType: .URL)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = URL(string: urlStr) {
                let title = item.string(forType: urlNameType)
                appendURL(url, title: title)
            }
        }

        // Fallback via readObjects(forClasses: [NSURL.self])
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            let fallbackTitle = pasteboard.string(forType: urlNameType)
            for url in urls where !url.isFileURL {
                appendURL(url, title: fallbackTitle)
            }
        }

        return payloads
    }

    // MARK: - Priority 3: Images

    private static func readImagePayloads(from pasteboard: NSPasteboard) -> [ImagePayload] {
        var payloads: [ImagePayload] = []

        for (index, item) in (pasteboard.pasteboardItems ?? []).enumerated() {
            if let pngData = item.data(forType: .png),
               let (width, height) = imageDimensions(from: pngData) {
                let suggestedName = suggestedImageName(for: item, index: index)
                payloads.append(
                    ImagePayload(
                        pngData: pngData,
                        pixelWidth: width,
                        pixelHeight: height,
                        suggestedFileName: suggestedName
                    )
                )
                continue
            }

            if let tiffData = item.data(forType: .tiff),
               let bitmap = NSBitmapImageRep(data: tiffData),
               let pngData = bitmap.representation(using: .png, properties: [:]) {
                let suggestedName = suggestedImageName(for: item, index: index)
                payloads.append(
                    ImagePayload(
                        pngData: pngData,
                        pixelWidth: bitmap.pixelsWide,
                        pixelHeight: bitmap.pixelsHigh,
                        suggestedFileName: suggestedName
                    )
                )
            }
        }

        if !payloads.isEmpty {
            return payloads
        }

        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage] {
            for (index, image) in images.enumerated() {
                if let converted = convertImageToPNG(image) {
                    let name = images.count > 1 ? "Image-\(index + 1).png" : "Image.png"
                    payloads.append(
                        ImagePayload(
                            pngData: converted.pngData,
                            pixelWidth: converted.width,
                            pixelHeight: converted.height,
                            suggestedFileName: name
                        )
                    )
                }
            }
        }

        return payloads
    }

    private static func suggestedImageName(for item: NSPasteboardItem, index: Int) -> String {
        if let rawName = item.string(forType: urlNameType)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawName.isEmpty {
            if rawName.lowercased().hasSuffix(".png") {
                return rawName
            }
            return "\(rawName).png"
        }
        return index == 0 ? "Image.png" : "Image-\(index + 1).png"
    }

    private static func imageDimensions(from data: Data) -> (Int, Int)? {
        if let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        if let img = NSImage(data: data) {
            return (max(1, Int(img.size.width.rounded())), max(1, Int(img.size.height.rounded())))
        }
        return nil
    }

    private static func convertImageToPNG(_ image: NSImage) -> (pngData: Data, width: Int, height: Int)? {
        if let bitmap = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first,
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            return (pngData, max(1, bitmap.pixelsWide), max(1, bitmap.pixelsHigh))
        }
        if let tiffData = image.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            return (pngData, max(1, bitmap.pixelsWide), max(1, bitmap.pixelsHigh))
        }
        return nil
    }

    // MARK: - Priority 4: Text (with strict single-line http/https URL promotion)

    private static func readTextOrPromotedURLPayloads(from pasteboard: NSPasteboard) -> [ShelfItemPayload] {
        var payloads: [ShelfItemPayload] = []
        let items = pasteboard.pasteboardItems ?? []

        for item in items {
            let rtfData = item.data(forType: .rtf)
            var plainText = item.string(forType: .string)
            if plainText == nil, let rtfData,
               let attributed = NSAttributedString(rtf: rtfData, documentAttributes: nil) {
                plainText = attributed.string
            }

            guard let text = plainText, !text.isEmpty || rtfData != nil else {
                continue
            }

            if rtfData == nil, let promotedURL = strictHTTPURL(from: text) {
                payloads.append(.url(URLPayload(url: promotedURL, title: nil)))
            } else {
                payloads.append(.text(TextPayload(plainText: text, rtfData: rtfData)))
            }
        }

        if !payloads.isEmpty {
            return payloads
        }

        let rtfData = pasteboard.data(forType: .rtf)
        var plainText = pasteboard.string(forType: .string)
        if plainText == nil, let rtfData,
           let attributed = NSAttributedString(rtf: rtfData, documentAttributes: nil) {
            plainText = attributed.string
        }

        if let text = plainText, !text.isEmpty || rtfData != nil {
            if rtfData == nil, let promotedURL = strictHTTPURL(from: text) {
                return [.url(URLPayload(url: promotedURL, title: nil))]
            }
            return [.text(TextPayload(plainText: text, rtfData: rtfData))]
        }

        return []
    }

    private static func strictHTTPURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              !trimmed.contains(where: \.isNewline) else {
            return nil
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return nil
        }
        guard let url = URL(string: trimmed),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }
}
