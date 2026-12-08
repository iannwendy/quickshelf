import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum FileMetadataInspector {
    /// Inspects a shelf item off `@MainActor` without decoding full image pixels or rendering PDF pages.
    public static func inspect(item: ShelfItem) async -> FileMetadata {
        let workTask = Task.detached(priority: .utility) { () -> FileMetadata in
            switch item.payload {
            case .file(let filePayload):
                return inspectFile(filePayload)

            case .image(let imagePayload):
                let byteSize = Int64(imagePayload.pngData.count)
                let kind = UTType.png.localizedDescription ?? "PNG Image"
                let sizeText = QuickActionHelpers.formatByteCount(byteSize)
                let summary = "\(sizeText) · \(imagePayload.pixelWidth)×\(imagePayload.pixelHeight)"
                return FileMetadata(
                    byteSize: byteSize,
                    pixelWidth: imagePayload.pixelWidth,
                    pixelHeight: imagePayload.pixelHeight,
                    pdfPageCount: nil,
                    localizedKind: kind,
                    formattedSummary: summary
                )

            case .text(let textPayload):
                let isRich = textPayload.rtfData != nil
                let byteSize = Int64(textPayload.rtfData?.count ?? textPayload.plainText.utf8.count)
                let kind = isRich ? "Rich Text" : "Plain Text"
                let count = textPayload.plainText.count
                let charWord = count == 1 ? "char" : "chars"
                return FileMetadata(
                    byteSize: byteSize,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    pdfPageCount: nil,
                    localizedKind: kind,
                    formattedSummary: "\(count) \(charWord) · \(kind)"
                )

            case .url(let urlPayload):
                let kind = "Web Link"
                let summary = urlPayload.url.host ?? urlPayload.url.absoluteString
                return FileMetadata(
                    byteSize: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    pdfPageCount: nil,
                    localizedKind: kind,
                    formattedSummary: summary
                )
            }
        }

        return await workTask.value
    }

    // MARK: - Private File Probing

    private static func inspectFile(_ payload: FilePayload) -> FileMetadata {
        let url = payload.url.standardizedFileURL
        let fm = FileManager.default

        if QuickActionHelpers.isICloudPlaceholder(url: url) {
            return FileMetadata(
                byteSize: payload.fileSizeBytes,
                pixelWidth: nil,
                pixelHeight: nil,
                pdfPageCount: nil,
                localizedKind: "iCloud File",
                formattedSummary: "Not downloaded from iCloud"
            )
        }

        guard QuickActionHelpers.fileExistsOrSymlink(at: url, fileManager: fm) else {
            return FileMetadata(
                byteSize: nil,
                pixelWidth: nil,
                pixelHeight: nil,
                pdfPageCount: nil,
                localizedKind: nil,
                formattedSummary: "Missing file"
            )
        }

        let keys: Set<URLResourceKey> = [
            .fileSizeKey,
            .totalFileSizeKey,
            .isDirectoryKey,
            .isPackageKey,
            .contentTypeKey,
            .localizedTypeDescriptionKey
        ]
        let values = try? url.resourceValues(forKeys: keys)
        let isPackage = values?.isPackage ?? false
        let isDirectory = values?.isDirectory ?? payload.isDirectory

        let byteSize: Int64?
        if isDirectory && !isPackage {
            byteSize = nil
        } else if let size = values?.fileSize ?? values?.totalFileSize {
            byteSize = Int64(size)
        } else if let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let num = attrs[.size] as? NSNumber {
            byteSize = num.int64Value
        } else {
            byteSize = payload.fileSizeBytes
        }

        let localizedKind: String?
        if let desc = values?.localizedTypeDescription, !desc.isEmpty {
            localizedKind = desc
        } else if let utDesc = values?.contentType?.localizedDescription, !utDesc.isEmpty {
            localizedKind = utDesc
        } else if isPackage {
            localizedKind = "Package"
        } else if isDirectory {
            localizedKind = "Folder"
        } else {
            localizedKind = "File"
        }

        var pixelWidth: Int?
        var pixelHeight: Int?
        var pdfPageCount: Int?
        var isLockedPDF = false

        if !isDirectory && QuickActionHelpers.isImageURL(url) {
            if let dims = readImageDimensions(at: url) {
                pixelWidth = dims.width
                pixelHeight = dims.height
            }
        } else if !isDirectory && QuickActionHelpers.isPDFURL(url) {
            if let pdfDoc = CGPDFDocument(url as CFURL) {
                if pdfDoc.isEncrypted && !pdfDoc.isUnlocked {
                    isLockedPDF = true
                } else {
                    pdfPageCount = pdfDoc.numberOfPages
                }
            }
        }

        var summaryParts: [String] = []
        if let byteSize {
            summaryParts.append(QuickActionHelpers.formatByteCount(byteSize))
        } else if let localizedKind {
            summaryParts.append(localizedKind)
        }

        if let w = pixelWidth, let h = pixelHeight {
            summaryParts.append("\(w)×\(h)")
        } else if let pages = pdfPageCount {
            summaryParts.append("\(pages) \(pages == 1 ? "page" : "pages")")
        } else if isLockedPDF {
            summaryParts.append("Locked PDF")
        }

        let summary = summaryParts.isEmpty ? (localizedKind ?? "File") : summaryParts.joined(separator: " · ")

        return FileMetadata(
            byteSize: byteSize,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pdfPageCount: pdfPageCount,
            localizedKind: localizedKind,
            formattedSummary: summary
        )
    }

    private static func readImageDimensions(at url: URL) -> (width: Int, height: Int)? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
              let rawW = props[kCGImagePropertyPixelWidth] as? Int,
              let rawH = props[kCGImagePropertyPixelHeight] as? Int,
              rawW > 0, rawH > 0 else {
            return nil
        }

        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (5...8).contains(orientation)
        return swapsAxes ? (rawH, rawW) : (rawW, rawH)
    }
}
