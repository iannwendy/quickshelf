import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum PasteboardReadOptions: Sendable {
    public static let internalSourceShelfType = NSPasteboard.PasteboardType("com.quickshelf.internal-source-shelf")
    public static let internalItemIDsType = NSPasteboard.PasteboardType("com.quickshelf.internal-item-ids")
}

public enum PasteboardCodec {
    private static let filenamesPboardType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    private static let webURLsWithTitlesType = NSPasteboard.PasteboardType("WebURLsWithTitlesPboardType")
    private static let urlNameType = NSPasteboard.PasteboardType("public.url-name")

    private static let jpegType = NSPasteboard.PasteboardType("public.jpeg")
    private static let heicType = NSPasteboard.PasteboardType("public.heic")
    private static let webpType = NSPasteboard.PasteboardType("org.webmproject.webp")
    private static let gifType = NSPasteboard.PasteboardType("com.compuserve.gif")

    private static let orderedImageTypes: [NSPasteboard.PasteboardType] = [
        .png,
        .tiff,
        jpegType,
        heicType,
        webpType,
        gifType
    ]

    private static let blockedURLSchemes: Set<String> = [
        "javascript",
        "vbscript",
        "data",
        "about"
    ]

    /// Decodes payloads **per `NSPasteboardItem`** in strict order (preserving mixed multi-item drags):
    /// 1. `.fileURL` (resolving Finder `file:///.file/id=...` reference URLs + NFC dedup) or `NSFilenamesPboardType` -> `.file`
    /// 2. Image data (`.png`, `.tiff`, `public.jpeg`, `public.heic`, `org.webmproject.webp`, `com.compuserve.gif`) -> `.image`
    ///    *(beats `.URL` on browser `<img>` drags!)*
    /// 3. `.URL` + `public.url-name` (or `WebURLsWithTitlesPboardType`) -> `.url`
    /// 4. `.rtf` / `.string` (rejecting whitespace-only plain text, promoting strict `http`/`https`) -> `.text` / `.url`
    ///
    /// Falls back to pasteboard-level `WebURLsWithTitlesPboardType`, `NSFilenamesPboardType`,
    /// `readObjects`, and raw pasteboard strings when `pasteboardItems` yields nothing.
    public static func readPayloads(
        from pasteboard: NSPasteboard,
        fileManager: FileManager = .default
    ) -> [ShelfItemPayload] {
        var payloads: [ShelfItemPayload] = []
        var seenFileDedupKeys = Set<String>()
        var seenURLStrings = Set<String>()
        var decodedImageCount = 0

        func appendFileURL(_ candidateURL: URL) -> Bool {
            guard candidateURL.isFileURL else { return false }
            guard let resolved = resolveFileURL(candidateURL) else { return false }
            let dedupKey = FilePayload.canonicalDedupPath(for: resolved)
            guard !dedupKey.isEmpty, seenFileDedupKeys.insert(dedupKey).inserted else {
                return true // Recognized as a file URL, already deduplicated
            }
            payloads.append(.file(makeFilePayload(url: resolved, fileManager: fileManager)))
            return true
        }

        func appendURL(_ candidateURL: URL, title: String?) -> Bool {
            guard isAllowedIngestURL(candidateURL) else { return false }
            let key = candidateURL.absoluteString
            guard seenURLStrings.insert(key).inserted else {
                return true
            }
            let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            payloads.append(
                .url(URLPayload(url: candidateURL, title: (cleanTitle?.isEmpty == false) ? cleanTitle : nil))
            )
            return true
        }

        let pbItems = pasteboard.pasteboardItems ?? []
        for item in pbItems {
            // Internal QuickShelf virtual image drag: if materialized to a temp `.fileURL` for
            // Chrome/Slack compatibility, preserve its `.image` identity on Shelf A -> Shelf B drags.
            if item.string(forType: PasteboardReadOptions.internalSourceShelfType) != nil,
               let imagePayload = decodeImagePayload(from: item, imageIndex: decodedImageCount) {
                decodedImageCount += 1
                payloads.append(.image(imagePayload))
                continue
            }

            // Priority 1: File URLs / NSFilenamesPboardType on this item
            if let fileURLString = item.string(forType: .fileURL),
               let rawNSURL = NSURL(string: fileURLString),
               rawNSURL.isFileURL {
                let resolvedURL: URL?
                if rawNSURL.isFileReferenceURL() {
                    resolvedURL = rawNSURL.filePathURL
                } else {
                    resolvedURL = rawNSURL as URL
                }
                if let resolvedURL, appendFileURL(resolvedURL) {
                    continue
                }
            }

            if item.types.contains(filenamesPboardType),
               let filenames = item.propertyList(forType: filenamesPboardType) as? [String],
               !filenames.isEmpty {
                var decodedAnyFile = false
                for rawPath in filenames where !rawPath.isEmpty {
                    if appendFileURL(URL(fileURLWithPath: rawPath)) {
                        decodedAnyFile = true
                    }
                }
                if decodedAnyFile {
                    continue
                }
            }

            // Priority 2: Image data (beats `.URL` on Safari/Chrome <img> drags!)
            if let imagePayload = decodeImagePayload(from: item, imageIndex: decodedImageCount) {
                decodedImageCount += 1
                payloads.append(.image(imagePayload))
                continue
            }

            // Priority 3: Web / Non-file URLs
            if item.types.contains(webURLsWithTitlesType),
               let webList = item.propertyList(forType: webURLsWithTitlesType) as? [Any],
               decodeWebURLsList(webList, appendURL: appendURL) {
                continue
            }

            if let rawURLStr = item.string(forType: .URL)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawURLStr.isEmpty,
               let candidateURL = URL(string: rawURLStr),
               !candidateURL.isFileURL {
                let title = item.string(forType: urlNameType)
                if appendURL(candidateURL, title: title) {
                    continue
                }
                // Rejected disallowed scheme (e.g. javascript:, about:blank) — do not fall through to text.
                if let scheme = candidateURL.scheme?.lowercased(), blockedURLSchemes.contains(scheme) {
                    continue
                }
            }

            // Priority 4: Rich / Plain Text (reject whitespace-only plain text; promote strict http/https)
            if let textOrURL = decodeTextOrPromotedURL(
                rtfData: item.data(forType: .rtf),
                plainText: item.string(forType: .string),
                seenURLStrings: &seenURLStrings
            ) {
                payloads.append(textOrURL)
            }
        }

        if !payloads.isEmpty {
            return payloads
        }

        // Pasteboard-level fallbacks for legacy writers that do not populate individual NSPasteboardItems:
        let pasteboardTypes = Set(pasteboard.types ?? [])
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            for url in urls where url.isFileURL {
                _ = appendFileURL(url)
            }
        }
        if pasteboardTypes.contains(filenamesPboardType),
           let filenames = pasteboard.propertyList(forType: filenamesPboardType) as? [String] {
            for path in filenames where !path.isEmpty {
                _ = appendFileURL(URL(fileURLWithPath: path))
            }
        }
        if !payloads.isEmpty {
            return payloads
        }

        if let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           !images.isEmpty {
            for (index, image) in images.enumerated() {
                if let converted = convertImageToPNG(image) {
                    let name = images.count > 1 ? "Image-\(index + 1).png" : "Image.png"
                    payloads.append(
                        .image(
                            ImagePayload(
                                pngData: converted.pngData,
                                pixelWidth: converted.width,
                                pixelHeight: converted.height,
                                suggestedFileName: name
                            )
                        )
                    )
                }
            }
            if !payloads.isEmpty {
                return payloads
            }
        }

        if pasteboardTypes.contains(webURLsWithTitlesType),
           let webList = pasteboard.propertyList(forType: webURLsWithTitlesType) as? [Any],
           decodeWebURLsList(webList, appendURL: appendURL) {
            return payloads
        }

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] {
            let fallbackTitle = pasteboard.string(forType: urlNameType)
            for url in urls where !url.isFileURL {
                _ = appendURL(url, title: fallbackTitle)
            }
            if !payloads.isEmpty {
                return payloads
            }
        }

        if let textOrURL = decodeTextOrPromotedURL(
            rtfData: pasteboard.data(forType: .rtf),
            plainText: pasteboard.string(forType: .string),
            seenURLStrings: &seenURLStrings
        ) {
            return [textOrURL]
        }

        return []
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

    /// Sanitizes an untrusted filename: strips `/`, `:`, `\`, `\0`, control characters, path traversal (`..`),
    /// and leading dots, enforces `requiredExtension` if provided, and caps UTF-8 byte length to `<= 200`
    /// bytes at a safe grapheme-cluster boundary while preserving the file extension.
    public static func sanitizeFileName(
        _ raw: String,
        defaultBase: String = "Item",
        requiredExtension: String? = nil
    ) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Replace illegal path characters and control characters with "-"
        var cleanedScalars = String.UnicodeScalarView()
        let controlSet = CharacterSet.controlCharacters
        for scalar in trimmed.unicodeScalars {
            if scalar == "/" || scalar == ":" || scalar == "\\" || scalar == "\0" || controlSet.contains(scalar) {
                cleanedScalars.append("-")
            } else {
                cleanedScalars.append(scalar)
            }
        }

        var cleaned = String(cleanedScalars)
        // Strip path traversal sequences
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "")
        }
        // Collapse repeated separators created by replacing "../" sequences
        while cleaned.contains("--") {
            cleaned = cleaned.replacingOccurrences(of: "--", with: "-")
        }
        // Trim leading dots, dashes, and whitespace so hidden/relative names can't slip through
        while let first = cleaned.first, first == "." || first == "-" || first.isWhitespace {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanDefaultBase = defaultBase.isEmpty ? "Item" : defaultBase
        if cleaned.isEmpty {
            cleaned = cleanDefaultBase
        }

        // Normalize required extension
        let normalizedRequiredExt: String? = {
            guard let ext = requiredExtension?
                .trimmingCharacters(in: CharacterSet(charactersIn: ". \t\r\n"))
                .lowercased(),
                  !ext.isEmpty else {
                return nil
            }
            return ext
        }()

        if let reqExt = normalizedRequiredExt {
            if !cleaned.lowercased().hasSuffix(".\(reqExt)") {
                cleaned += ".\(reqExt)"
            }
        }

        // Split base and extension to preserve extension when capping UTF-8 byte length <= 200
        let maxUTF8Bytes = 200
        if cleaned.utf8.count <= maxUTF8Bytes {
            return cleaned
        }

        let extSuffix: String
        let basePart: String
        if let reqExt = normalizedRequiredExt {
            extSuffix = ".\(reqExt)"
            basePart = String(cleaned.dropLast(extSuffix.count))
        } else if let dotIdx = cleaned.lastIndex(of: "."), dotIdx != cleaned.startIndex {
            let candidateExt = String(cleaned[cleaned.index(after: dotIdx)...])
            if !candidateExt.isEmpty && candidateExt.utf8.count <= 16 && !candidateExt.contains(" ") {
                extSuffix = ".\(candidateExt)"
                basePart = String(cleaned[..<dotIdx])
            } else {
                extSuffix = ""
                basePart = cleaned
            }
        } else {
            extSuffix = ""
            basePart = cleaned
        }

        let maxBaseBytes = max(1, maxUTF8Bytes - extSuffix.utf8.count)
        var truncatedBase = ""
        var byteCount = 0
        for char in basePart {
            let charBytes = char.utf8.count
            if byteCount + charBytes > maxBaseBytes {
                break
            }
            truncatedBase.append(char)
            byteCount += charBytes
        }
        truncatedBase = truncatedBase.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if truncatedBase.isEmpty {
            truncatedBase = String(cleanDefaultBase.prefix(maxBaseBytes))
        }

        return truncatedBase + extSuffix
    }

    /// Lightweight check used by Menu Bar / Clipboard commands to test whether `pasteboard`
    /// currently carries any supported file, promise, image, URL, or non-whitespace text content.
    public static func hasSupportedContent(on pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types, !types.isEmpty else {
            return false
        }

        let typeSet = Set(types)
        if typeSet.contains(.fileURL) || typeSet.contains(filenamesPboardType) {
            return true
        }
        for imageType in orderedImageTypes where typeSet.contains(imageType) {
            return true
        }
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        for promiseType in promiseTypes where typeSet.contains(promiseType) {
            return true
        }
        if typeSet.contains(.rtf) {
            return true
        }
        if typeSet.contains(.URL) || typeSet.contains(webURLsWithTitlesType) || typeSet.contains(.string) {
            return !readPayloads(from: pasteboard).isEmpty
        }
        return false
    }

    /// Builds an enriched `FilePayload` including macOS package (`.app`/`.pages`/`.rtfd`)
    /// and offloaded iCloud `.icloud` placeholder detection (P1-13).
    public static func makeFilePayload(
        url: URL,
        fileManager: FileManager = .default,
        isTemporaryManaged: Bool = false
    ) -> FilePayload {
        let canonical = FilePayload.canonicalFileURL(from: url)
        let path = canonical.path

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
        let resourceValues = try? fileURL.resourceValues(
            forKeys: [.isPackageKey, .ubiquitousItemDownloadingStatusKey]
        )

        var isPackage = resourceValues?.isPackage ?? false
        if !isPackage && isDirectory {
            let ext = fileURL.pathExtension.lowercased()
            if !ext.isEmpty,
               let utType = UTType(filenameExtension: ext),
               utType.conforms(to: .package) {
                isPackage = true
            }
        }

        let lastName = fileURL.lastPathComponent
        let isDotICloud = lastName.hasPrefix(".") && fileURL.pathExtension.lowercased() == "icloud"
        let isNotDownloaded = (resourceValues?.ubiquitousItemDownloadingStatus == .notDownloaded)
        let isICloudPlaceholder = isDotICloud || isNotDownloaded

        let displayName = lastName.isEmpty ? path : lastName

        return FilePayload(
            url: fileURL,
            displayName: displayName,
            isDirectory: isDirectory,
            fileSizeBytes: fileSizeBytes,
            isPackage: isPackage,
            isICloudPlaceholder: isICloudPlaceholder,
            isTemporaryManaged: isTemporaryManaged
        )
    }

    // MARK: - Private Decoders

    private static func resolveFileURL(_ url: URL) -> URL? {
        guard url.isFileURL else { return nil }
        let nsURL = url as NSURL
        if nsURL.isFileReferenceURL() {
            guard let resolved = nsURL.filePathURL else {
                return nil
            }
            let path = resolved.path
            guard !path.isEmpty, !path.hasPrefix("/.file/id=") else {
                return nil
            }
            return URL(fileURLWithPath: path)
        }
        let path = url.standardizedFileURL.path
        guard !path.isEmpty, !path.hasPrefix("/.file/id=") else {
            return nil
        }
        return URL(fileURLWithPath: path)
    }

    private static func isAllowedIngestURL(_ url: URL) -> Bool {
        guard !url.isFileURL,
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty else {
            return false
        }
        if blockedURLSchemes.contains(scheme) {
            return false
        }
        return true
    }

    private static func decodeWebURLsList(
        _ webList: [Any],
        appendURL: (URL, String?) -> Bool
    ) -> Bool {
        guard webList.count >= 1,
              let urlStrings = webList[0] as? [String],
              !urlStrings.isEmpty else {
            return false
        }
        let titles = (webList.count >= 2 ? (webList[1] as? [String]) : nil) ?? []
        var decodedAny = false
        for (idx, urlStr) in urlStrings.enumerated() {
            if let url = URL(string: urlStr) {
                let title = idx < titles.count ? titles[idx] : nil
                if appendURL(url, title) {
                    decodedAny = true
                }
            }
        }
        return decodedAny
    }

    private static func decodeImagePayload(
        from item: NSPasteboardItem,
        imageIndex: Int
    ) -> ImagePayload? {
        for type in orderedImageTypes {
            guard let rawData = item.data(forType: type), !rawData.isEmpty else {
                continue
            }

            if type == .png {
                if let (width, height) = imageDimensions(from: rawData) {
                    return ImagePayload(
                        pngData: rawData,
                        pixelWidth: width,
                        pixelHeight: height,
                        suggestedFileName: suggestedImageName(for: item, index: imageIndex)
                    )
                }
                continue
            }

            if let converted = convertEncodedImageDataToPNG(rawData) {
                return ImagePayload(
                    pngData: converted.pngData,
                    pixelWidth: converted.width,
                    pixelHeight: converted.height,
                    suggestedFileName: suggestedImageName(for: item, index: imageIndex)
                )
            }
        }
        return nil
    }

    private static func suggestedImageName(for item: NSPasteboardItem, index: Int) -> String {
        let fallback = index == 0 ? "Image.png" : "Image-\(index + 1).png"
        if let rawName = item.string(forType: urlNameType)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawName.isEmpty {
            return sanitizeFileName(rawName, defaultBase: index == 0 ? "Image" : "Image-\(index + 1)", requiredExtension: "png")
        }
        return fallback
    }

    private static func imageDimensions(from data: Data) -> (Int, Int)? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = props[kCGImagePropertyPixelWidth] as? Int,
           let height = props[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            return (width, height)
        }
        if let rep = NSBitmapImageRep(data: data), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        if let img = NSImage(data: data), img.size.width > 0, img.size.height > 0 {
            return (max(1, Int(img.size.width.rounded())), max(1, Int(img.size.height.rounded())))
        }
        return nil
    }

    private static func convertEncodedImageDataToPNG(_ data: Data) -> (pngData: Data, width: Int, height: Int)? {
        // Primary path: ImageIO CGImageSource (supports JPEG, HEIC, WebP, GIF, TIFF cleanly)
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            let mutableData = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) {
                CGImageDestinationAddImage(destination, cgImage, nil)
                if CGImageDestinationFinalize(destination), mutableData.length > 0 {
                    return (mutableData as Data, max(1, cgImage.width), max(1, cgImage.height))
                }
            }
        }
        // Fallback path: AppKit NSBitmapImageRep
        if let bitmap = NSBitmapImageRep(data: data),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            return (pngData, max(1, bitmap.pixelsWide), max(1, bitmap.pixelsHigh))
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

    private static func decodeTextOrPromotedURL(
        rtfData: Data?,
        plainText: String?,
        seenURLStrings: inout Set<String>
    ) -> ShelfItemPayload? {
        var resolvedPlain = plainText
        if resolvedPlain == nil, let rtfData,
           let attributed = NSAttributedString(rtf: rtfData, documentAttributes: nil) {
            resolvedPlain = attributed.string
        }

        guard let text = resolvedPlain else {
            return nil
        }

        // P2-01: Reject whitespace-only plain-text drags (preserve RTF if non-empty rtfData is provided)
        if rtfData == nil {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
        } else if text.isEmpty && (rtfData?.isEmpty ?? true) {
            return nil
        }

        if rtfData == nil, let promotedURL = strictHTTPURL(from: text) {
            if seenURLStrings.insert(promotedURL.absoluteString).inserted {
                return .url(URLPayload(url: promotedURL, title: nil))
            }
            return nil
        }

        // Reject standalone blocked URL strings like "javascript:alert(1)" or "about:blank"
        if rtfData == nil, isBlockedStandaloneURLString(text) {
            return nil
        }

        return .text(TextPayload(plainText: text, rtfData: rtfData))
    }

    private static func isBlockedStandaloneURLString(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: \.isWhitespace),
              !trimmed.contains(where: \.isNewline),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased() else {
            return false
        }
        return blockedURLSchemes.contains(scheme)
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
