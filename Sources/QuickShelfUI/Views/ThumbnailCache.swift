import AppKit
import CoreGraphics
import ImageIO
import QuickLookThumbnailing
import QuickShelfCore

@MainActor
public final class ThumbnailCache {
    public static let shared = ThumbnailCache()

    public let maxEntries: Int

    /// Deterministic bounded LRU memory cache (newest at end).
    private var entries: [String: NSImage] = [:]
    private var lruKeys: [String] = []

    private struct ActiveRequest {
        var qlRequest: QLThumbnailGenerator.Request?
        var task: Task<Void, Never>?
    }

    private var activeRequests: [UUID: ActiveRequest] = [:]

    public var cachedCount: Int {
        entries.count
    }

    public var activeRequestCount: Int {
        activeRequests.count
    }

    public init(maxEntries: Int = 128) {
        self.maxEntries = max(1, maxEntries)
    }

    /// Returns a cancellable token; invokes completion on `@MainActor` with a rendered `NSImage`
    /// (2x Retina `QLThumbnailGenerator`, `ImageIO`/`CGPDFDocument`/`NSWorkspace` fallback, or inline image/text/URL card preview).
    @discardableResult
    public func requestThumbnail(
        for item: ShelfItem,
        size: CGSize,
        scale: CGFloat = 2.0,
        completion: @escaping @MainActor (NSImage) -> Void
    ) -> UUID {
        let token = UUID()
        let normalizedSize = CGSize(width: max(16, size.width), height: max(16, size.height))
        let normalizedScale = max(1.0, scale)
        let key = cacheKey(for: item, size: normalizedSize, scale: normalizedScale)

        if let cached = lookupCached(forKey: key) {
            completion(cached)
            return token
        }

        switch item.payload {
        case .text(let textPayload):
            let rendered = Self.renderTextCardPreview(payload: textPayload, size: normalizedSize)
            store(rendered, forKey: key)
            completion(rendered)
            return token

        case .url(let urlPayload):
            let rendered = Self.renderURLCardPreview(payload: urlPayload, size: normalizedSize)
            store(rendered, forKey: key)
            completion(rendered)
            return token

        case .image(let imagePayload):
            let pngData = imagePayload.pngData
            let maxPixel = Int(max(normalizedSize.width, normalizedSize.height) * normalizedScale)
            let task = Task { [weak self] in
                let cgImage = await Task.detached(priority: .userInitiated) {
                    Self.decodeThumbnailCGImage(fromData: pngData, maxPixelSize: maxPixel)
                }.value
                guard let self, self.activeRequests.removeValue(forKey: token) != nil, !Task.isCancelled else {
                    return
                }
                let finalImage: NSImage
                if let cgImage {
                    finalImage = NSImage(cgImage: cgImage, size: Self.aspectFitSize(for: cgImage, in: normalizedSize))
                } else if let decoded = NSImage(data: pngData) {
                    decoded.size = normalizedSize
                    finalImage = decoded
                } else {
                    finalImage = Self.makeSymbolFallback(symbolName: "photo.fill", size: normalizedSize, tint: .systemPurple)
                }
                self.store(finalImage, forKey: key)
                completion(finalImage)
            }
            activeRequests[token] = ActiveRequest(qlRequest: nil, task: task)
            return token

        case .file(let filePayload):
            let url = filePayload.url
            let isFolderOrApp = (filePayload.isDirectory && !filePayload.isPackage)
                || url.pathExtension.lowercased() == "app"
                || filePayload.isICloudPlaceholder

            if isFolderOrApp || !Self.fileExistsLocally(at: url) {
                let icon = Self.workspaceIcon(for: url, size: normalizedSize)
                store(icon, forKey: key)
                completion(icon)
                return token
            }

            if HeadlessRuntime.isHeadless() || NSApplication.shared.activationPolicy() == .prohibited {
                let isImage = item.isImageFile
                let isPDF = item.isPDFFile
                let maxPixel = Int(max(normalizedSize.width, normalizedSize.height) * normalizedScale)
                let task = Task { [weak self] in
                    let cgImage = await Task.detached(priority: .userInitiated) {
                        Self.generateLocalFileCGImage(
                            url: url,
                            isImageFile: isImage,
                            isPDFFile: isPDF,
                            targetSize: normalizedSize,
                            scale: normalizedScale,
                            maxPixelSize: maxPixel
                        )
                    }.value
                    guard let self, self.activeRequests.removeValue(forKey: token) != nil, !Task.isCancelled else {
                        return
                    }
                    let finalImage: NSImage
                    if let cgImage {
                        finalImage = NSImage(cgImage: cgImage, size: Self.aspectFitSize(for: cgImage, in: normalizedSize))
                    } else {
                        finalImage = Self.workspaceIcon(for: url, size: normalizedSize)
                    }
                    self.store(finalImage, forKey: key)
                    completion(finalImage)
                }
                activeRequests[token] = ActiveRequest(qlRequest: nil, task: task)
                return token
            }

            // Live macOS: request 2x Retina thumbnail from QuickLookThumbnailing with off-main fallback.
            let qlRequest = QLThumbnailGenerator.Request(
                fileAt: url,
                size: normalizedSize,
                scale: normalizedScale,
                representationTypes: .thumbnail
            )
            qlRequest.iconMode = false
            activeRequests[token] = ActiveRequest(qlRequest: qlRequest, task: nil)

            let isImage = item.isImageFile
            let isPDF = item.isPDFFile
            let maxPixel = Int(max(normalizedSize.width, normalizedSize.height) * normalizedScale)

            QLThumbnailGenerator.shared.generateBestRepresentation(for: qlRequest) { [weak self] representation, _ in
                let qlCGImage: CGImage? = representation?.cgImage
                Task { @MainActor [weak self] in
                    guard let self, self.activeRequests[token] != nil else { return }

                    if let qlCGImage {
                        self.activeRequests.removeValue(forKey: token)
                        let img = NSImage(cgImage: qlCGImage, size: Self.aspectFitSize(for: qlCGImage, in: normalizedSize))
                        self.store(img, forKey: key)
                        completion(img)
                        return
                    }

                    // Fallback off-main if QLThumbnailGenerator did not produce a representation
                    let fallbackTask = Task { [weak self] in
                        let fallbackCG = await Task.detached(priority: .userInitiated) {
                            Self.generateLocalFileCGImage(
                                url: url,
                                isImageFile: isImage,
                                isPDFFile: isPDF,
                                targetSize: normalizedSize,
                                scale: normalizedScale,
                                maxPixelSize: maxPixel
                            )
                        }.value
                        guard let self, self.activeRequests.removeValue(forKey: token) != nil, !Task.isCancelled else {
                            return
                        }
                        let img: NSImage
                        if let fallbackCG {
                            img = NSImage(cgImage: fallbackCG, size: Self.aspectFitSize(for: fallbackCG, in: normalizedSize))
                        } else {
                            img = Self.workspaceIcon(for: url, size: normalizedSize)
                        }
                        self.store(img, forKey: key)
                        completion(img)
                    }
                    self.activeRequests[token] = ActiveRequest(qlRequest: nil, task: fallbackTask)
                }
            }
            return token
        }
    }

    public func cancelRequest(_ token: UUID) {
        guard let active = activeRequests.removeValue(forKey: token) else { return }
        if let qlRequest = active.qlRequest {
            QLThumbnailGenerator.shared.cancel(qlRequest)
        }
        active.task?.cancel()
    }

    public func cancelAll(for tokens: [UUID]) {
        for token in tokens {
            cancelRequest(token)
        }
    }

    public func clearCache() {
        entries.removeAll(keepingCapacity: false)
        lruKeys.removeAll(keepingCapacity: false)
    }

    /// Fast synchronous image suitable for immediate first-frame display (for top 3 stack cards or offscreen Visual QA).
    public func synchronousPreview(for item: ShelfItem, size: CGSize, scale: CGFloat = 2.0) -> NSImage {
        let normalizedSize = CGSize(width: max(16, size.width), height: max(16, size.height))
        let normalizedScale = max(1.0, scale)
        let key = cacheKey(for: item, size: normalizedSize, scale: normalizedScale)
        if let cached = lookupCached(forKey: key) {
            return cached
        }

        switch item.payload {
        case .text(let textPayload):
            let img = Self.renderTextCardPreview(payload: textPayload, size: normalizedSize)
            store(img, forKey: key)
            return img

        case .url(let urlPayload):
            let img = Self.renderURLCardPreview(payload: urlPayload, size: normalizedSize)
            store(img, forKey: key)
            return img

        case .image(let imagePayload):
            let maxPixel = Int(max(normalizedSize.width, normalizedSize.height) * normalizedScale)
            if let cgImage = Self.decodeThumbnailCGImage(fromData: imagePayload.pngData, maxPixelSize: maxPixel) {
                let img = NSImage(cgImage: cgImage, size: Self.aspectFitSize(for: cgImage, in: normalizedSize))
                store(img, forKey: key)
                return img
            }
            return Self.makeSymbolFallback(symbolName: "photo.fill", size: normalizedSize, tint: .systemPurple)

        case .file(let filePayload):
            if HeadlessRuntime.isHeadless(),
               !filePayload.isDirectory,
               !filePayload.isICloudPlaceholder,
               Self.fileExistsLocally(at: filePayload.url),
               (item.isImageFile || item.isPDFFile) {
                let maxPixel = Int(max(normalizedSize.width, normalizedSize.height) * normalizedScale)
                if let cgImage = Self.generateLocalFileCGImage(
                    url: filePayload.url,
                    isImageFile: item.isImageFile,
                    isPDFFile: item.isPDFFile,
                    targetSize: normalizedSize,
                    scale: normalizedScale,
                    maxPixelSize: maxPixel
                ) {
                    let img = NSImage(cgImage: cgImage, size: Self.aspectFitSize(for: cgImage, in: normalizedSize))
                    store(img, forKey: key)
                    return img
                }
            }
            return Self.workspaceIcon(for: filePayload.url, size: normalizedSize)
        }
    }

    // MARK: - Bounded LRU Internals

    private func cacheKey(for item: ShelfItem, size: CGSize, scale: CGFloat) -> String {
        "\(item.contentKey)|\(Int(size.width.rounded()))x\(Int(size.height.rounded()))@\(Int((scale * 10).rounded()))"
    }

    private func lookupCached(forKey key: String) -> NSImage? {
        guard let image = entries[key] else { return nil }
        if let idx = lruKeys.firstIndex(of: key) {
            lruKeys.remove(at: idx)
            lruKeys.append(key)
        }
        return image
    }

    private func store(_ image: NSImage, forKey key: String) {
        if let idx = lruKeys.firstIndex(of: key) {
            lruKeys.remove(at: idx)
        }
        entries[key] = image
        lruKeys.append(key)
        while lruKeys.count > maxEntries {
            let evicted = lruKeys.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    // MARK: - Off-Main Image / PDF Decoders

    nonisolated private static func fileExistsLocally(at url: URL) -> Bool {
        let path = url.path
        return FileManager.default.fileExists(atPath: path)
    }

    nonisolated private static func decodeThumbnailCGImage(fromData data: Data, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    nonisolated private static func generateLocalFileCGImage(
        url: URL,
        isImageFile: Bool,
        isPDFFile: Bool,
        targetSize: CGSize,
        scale: CGFloat,
        maxPixelSize: Int
    ) -> CGImage? {
        if isImageFile {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize)
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        if isPDFFile {
            return renderPDFPageZeroCGImage(url: url, targetSize: targetSize, scale: scale)
        }

        return nil
    }

    nonisolated private static func renderPDFPageZeroCGImage(url: URL, targetSize: CGSize, scale: CGFloat) -> CGImage? {
        guard let document = CGPDFDocument(url as CFURL),
              !document.isEncrypted,
              let page = document.page(at: 1) else {
            return nil
        }

        let mediaBox = page.getBoxRect(.mediaBox)
        guard mediaBox.width > 0, mediaBox.height > 0 else { return nil }

        let aspect = mediaBox.width / mediaBox.height
        let drawWidth: CGFloat
        let drawHeight: CGFloat
        if aspect >= 1.0 {
            drawWidth = targetSize.width
            drawHeight = max(24, targetSize.width / aspect)
        } else {
            drawHeight = targetSize.height
            drawWidth = max(24, targetSize.height * aspect)
        }

        let pixelW = max(1, Int((drawWidth * scale).rounded()))
        let pixelH = max(1, Int((drawHeight * scale).rounded()))
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        ctx.interpolationQuality = .high

        let scaleX = CGFloat(pixelW) / mediaBox.width
        let scaleY = CGFloat(pixelH) / mediaBox.height
        ctx.scaleBy(x: scaleX, y: scaleY)
        ctx.translateBy(x: -mediaBox.minX, y: -mediaBox.minY)
        ctx.drawPDFPage(page)

        return ctx.makeImage()
    }

    private static func aspectFitSize(for cgImage: CGImage, in targetSize: CGSize) -> CGSize {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        guard w > 0, h > 0 else { return targetSize }
        let ratio = min(targetSize.width / w, targetSize.height / h)
        return CGSize(width: max(1, (w * ratio).rounded()), height: max(1, (h * ratio).rounded()))
    }

    private static func workspaceIcon(for url: URL, size: CGSize) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let copy = (icon.copy() as? NSImage) ?? icon
        copy.size = size
        return copy
    }

    private static func makeSymbolFallback(symbolName: String, size: CGSize, tint: NSColor) -> NSImage {
        NSImage(size: size, flipped: false) { rect in
            let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 10, yRadius: 10)
            tint.withAlphaComponent(0.16).setFill()
            bg.fill()
            let config = NSImage.SymbolConfiguration(pointSize: min(rect.width, rect.height) * 0.42, weight: .medium)
            if let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
                .withSymbolConfiguration(config) {
                let symSize = symbol.size
                let drawRect = NSRect(
                    x: rect.midX - symSize.width / 2,
                    y: rect.midY - symSize.height / 2,
                    width: symSize.width,
                    height: symSize.height
                )
                symbol.draw(in: drawRect)
            }
            return true
        }
    }

    // MARK: - Rich Card Previews (Text Snippets & URLs)

    private static func renderTextCardPreview(payload: TextPayload, size: CGSize) -> NSImage {
        let minDim = min(size.width, size.height)
        if minDim <= 36 {
            // Crisp compact document badge for small List row icons (28×28)
            let iconSize = CGSize(width: max(16, size.width), height: max(16, size.height))
            return NSImage(size: iconSize, flipped: true) { rect in
                let pageRect = rect.insetBy(dx: 2.5, dy: 1.5)
                let radius = max(3.5, minDim * 0.18)
                let path = NSBezierPath(roundedRect: pageRect, xRadius: radius, yRadius: radius)
                NSColor(srgbRed: 0.99, green: 0.985, blue: 0.965, alpha: 0.98).setFill()
                path.fill()
                NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.16).setStroke()
                path.lineWidth = 0.85
                path.stroke()

                let insetX = pageRect.minX + 4.5
                let fullW = max(6, pageRect.width - 9)
                NSColor.systemOrange.withAlphaComponent(0.85).setFill()
                NSBezierPath(roundedRect: NSRect(x: insetX, y: pageRect.minY + 4.5, width: fullW * 0.55, height: 2.0), xRadius: 1, yRadius: 1).fill()

                let lineColor = NSColor(srgbRed: 0.25, green: 0.28, blue: 0.34, alpha: 0.55)
                lineColor.setFill()
                let widths: [CGFloat] = [1.0, 0.88, 0.65]
                for (i, frac) in widths.enumerated() {
                    let y = pageRect.minY + 9.5 + CGFloat(i) * 4.2
                    guard y + 1.8 < pageRect.maxY - 2.5 else { break }
                    NSBezierPath(roundedRect: NSRect(x: insetX, y: y, width: fullW * frac, height: 1.6), xRadius: 0.8, yRadius: 0.8).fill()
                }
                return true
            }
        }

        let cardSize = CGSize(width: max(42, size.width * 0.93), height: max(46, size.height))
        return NSImage(size: cardSize, flipped: true) { rect in
            let cardRect = rect.insetBy(dx: 1, dy: 1)
            let path = NSBezierPath(roundedRect: cardRect, xRadius: 9, yRadius: 9)

            // Crisp frosted paper surface (high legibility on both light & dark glass)
            NSColor(srgbRed: 0.99, green: 0.985, blue: 0.965, alpha: 0.97).setFill()
            path.fill()

            NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.12).setStroke()
            path.lineWidth = 1.0
            path.stroke()

            // Subtle warm top accent bar
            let headerRect = NSRect(x: cardRect.minX + 7, y: cardRect.minY + 7, width: cardRect.width * 0.36, height: 2.5)
            let headerPath = NSBezierPath(roundedRect: headerRect, xRadius: 1.25, yRadius: 1.25)
            NSColor.systemOrange.withAlphaComponent(0.75).setFill()
            headerPath.fill()

            // Top snippet lines
            let snippet = payload.plainText
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(240)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineBreakMode = .byTruncatingTail
            paragraphStyle.lineSpacing = 1.6

            let fontSize = max(6.8, min(8.5, cardSize.height * 0.10))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .regular),
                .foregroundColor: NSColor(srgbRed: 0.16, green: 0.17, blue: 0.20, alpha: 0.92),
                .paragraphStyle: paragraphStyle
            ]

            let showWatermark = cardRect.height >= 64
            let bottomReserve: CGFloat = showWatermark ? 16 : 6
            let textRect = NSRect(
                x: cardRect.minX + 7,
                y: cardRect.minY + 13,
                width: cardRect.width - 14,
                height: max(10, cardRect.height - 13 - bottomReserve)
            )
            NSString(string: String(snippet)).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)

            if showWatermark {
                let badgeConfig = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
                if let sym = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil)?
                    .withSymbolConfiguration(badgeConfig) {
                    let tinted = Self.tintedSymbol(sym, color: NSColor.systemOrange.withAlphaComponent(0.55))
                    let symRect = NSRect(
                        x: cardRect.maxX - 17,
                        y: cardRect.maxY - 15,
                        width: 11,
                        height: 11
                    )
                    tinted.draw(in: symRect)
                }
            }
            return true
        }
    }

    private static func renderURLCardPreview(payload: URLPayload, size: CGSize) -> NSImage {
        let minDim = min(size.width, size.height)

        // Small List-row icon (<= 36pt): clean rounded teal globe badge with zero unreadable micro-text
        if minDim <= 36 {
            let iconSize = CGSize(width: max(16, size.width), height: max(16, size.height))
            return NSImage(size: iconSize, flipped: true) { rect in
                let badgeRect = rect.insetBy(dx: 1.5, dy: 1.5)
                let radius = max(5.0, minDim * 0.24)
                let path = NSBezierPath(roundedRect: badgeRect, xRadius: radius, yRadius: radius)

                NSColor.systemTeal.withAlphaComponent(0.18).setFill()
                path.fill()
                NSColor.systemTeal.withAlphaComponent(0.45).setStroke()
                path.lineWidth = 0.9
                path.stroke()

                let symConfig = NSImage.SymbolConfiguration(pointSize: minDim * 0.50, weight: .semibold)
                if let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?
                    .withSymbolConfiguration(symConfig) {
                    let tinted = Self.tintedSymbol(globe, color: .systemTeal)
                    let symSize = tinted.size
                    let drawRect = NSRect(
                        x: badgeRect.midX - symSize.width / 2,
                        y: badgeRect.midY - symSize.height / 2,
                        width: symSize.width,
                        height: symSize.height
                    )
                    tinted.draw(in: drawRect)
                }
                return true
            }
        }

        let cardSize = CGSize(width: max(42, size.width * 0.94), height: max(42, size.height))
        let host = payload.url.host ?? payload.url.absoluteString

        return NSImage(size: cardSize, flipped: true) { rect in
            let cardRect = rect.insetBy(dx: 1, dy: 1)
            let cornerRadius: CGFloat = cardRect.height >= 72 ? 9 : 8
            let path = NSBezierPath(roundedRect: cardRect, xRadius: cornerRadius, yRadius: cornerRadius)

            NSColor(srgbRed: 0.96, green: 0.985, blue: 1.0, alpha: 0.97).setFill()
            path.fill()

            NSColor(srgbRed: 0.0, green: 0.35, blue: 0.55, alpha: 0.16).setStroke()
            path.lineWidth = 1.0
            path.stroke()

            let hostParagraph = NSMutableParagraphStyle()
            hostParagraph.alignment = .center
            hostParagraph.lineBreakMode = .byTruncatingMiddle

            // Medium Grid tile (37..68pt): vertically center [globe + host] cleanly without clipped subtitle
            if cardRect.height < 70 {
                let circleDiameter: CGFloat = min(22, cardRect.width * 0.40)
                let hostFontSize: CGFloat = 8.0
                let hostHeight: CGFloat = 12.0
                let gap: CGFloat = 4.0
                let totalH = circleDiameter + gap + hostHeight
                let startY = cardRect.midY - totalH / 2.0

                let circleRect = NSRect(
                    x: cardRect.midX - circleDiameter / 2,
                    y: startY,
                    width: circleDiameter,
                    height: circleDiameter
                )
                NSColor.systemTeal.withAlphaComponent(0.16).setFill()
                NSBezierPath(ovalIn: circleRect).fill()

                let symConfig = NSImage.SymbolConfiguration(pointSize: circleDiameter * 0.56, weight: .semibold)
                if let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?
                    .withSymbolConfiguration(symConfig) {
                    let tinted = Self.tintedSymbol(globe, color: .systemTeal)
                    let symSize = tinted.size
                    let drawRect = NSRect(
                        x: circleRect.midX - symSize.width / 2,
                        y: circleRect.midY - symSize.height / 2,
                        width: symSize.width,
                        height: symSize.height
                    )
                    tinted.draw(in: drawRect)
                }

                let hostAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: hostFontSize, weight: .semibold),
                    .foregroundColor: NSColor(srgbRed: 0.10, green: 0.14, blue: 0.20, alpha: 0.95),
                    .paragraphStyle: hostParagraph
                ]
                let hostRect = NSRect(
                    x: cardRect.minX + 4,
                    y: circleRect.maxY + gap,
                    width: cardRect.width - 8,
                    height: hostHeight
                )
                NSString(string: host).draw(in: hostRect, withAttributes: hostAttrs)
                return true
            }

            // Large Desktop Stack card (>= 72pt): globe + host + bounded subtitle inside cardRect
            let circleDiameter: CGFloat = min(26, cardRect.width * 0.35)
            let circleRect = NSRect(
                x: cardRect.midX - circleDiameter / 2,
                y: cardRect.minY + 9,
                width: circleDiameter,
                height: circleDiameter
            )
            NSColor.systemTeal.withAlphaComponent(0.16).setFill()
            NSBezierPath(ovalIn: circleRect).fill()

            let symConfig = NSImage.SymbolConfiguration(pointSize: circleDiameter * 0.55, weight: .medium)
            if let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)?
                .withSymbolConfiguration(symConfig) {
                let tinted = Self.tintedSymbol(globe, color: .systemTeal)
                let symSize = tinted.size
                let drawRect = NSRect(
                    x: circleRect.midX - symSize.width / 2,
                    y: circleRect.midY - symSize.height / 2,
                    width: symSize.width,
                    height: symSize.height
                )
                tinted.draw(in: drawRect)
            }

            let hostAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8.8, weight: .semibold),
                .foregroundColor: NSColor(srgbRed: 0.10, green: 0.14, blue: 0.20, alpha: 0.95),
                .paragraphStyle: hostParagraph
            ]
            let hostRect = NSRect(
                x: cardRect.minX + 6,
                y: circleRect.maxY + 5,
                width: cardRect.width - 12,
                height: 13
            )
            NSString(string: host).draw(in: hostRect, withAttributes: hostAttrs)

            let subY = hostRect.maxY + 2
            let availableSubH = cardRect.maxY - subY - 5
            if availableSubH >= 10 {
                let subText: String
                if let title = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                    subText = title
                } else {
                    let pathStr = payload.url.path
                    subText = pathStr.isEmpty || pathStr == "/" ? payload.url.scheme ?? "https" : pathStr
                }

                let subParagraph = NSMutableParagraphStyle()
                subParagraph.alignment = .center
                subParagraph.lineBreakMode = .byTruncatingTail

                let subAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 7.5, weight: .regular),
                    .foregroundColor: NSColor(srgbRed: 0.35, green: 0.40, blue: 0.48, alpha: 0.90),
                    .paragraphStyle: subParagraph
                ]
                let subRect = NSRect(
                    x: cardRect.minX + 6,
                    y: subY,
                    width: cardRect.width - 12,
                    height: min(18, availableSubH)
                )
                NSString(string: subText).draw(with: subRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: subAttrs)
            }
            return true
        }
    }

    private static func tintedSymbol(_ image: NSImage, color: NSColor) -> NSImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        return NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }
}
