import Foundation

/// Delayed-garbage-collection temporary file cache for virtual drag-out payloads
/// (clipboard/promised images, text snippets, `.webloc` links) so Finder, Chrome,
/// Slack, Discord, and Electron receive real `.fileURL` paths that remain readable
/// even after a shelf auto-closes.
public actor TempDragFileCache {
    public static let shared = TempDragFileCache()

    public let baseDirectory: URL
    public let retentionInterval: TimeInterval

    public init(baseDirectory: URL? = nil, retentionInterval: TimeInterval = 600) {
        self.retentionInterval = max(0, retentionInterval)
        if let baseDirectory {
            self.baseDirectory = baseDirectory.standardizedFileURL
        } else {
            self.baseDirectory = Self.defaultBaseDirectory()
        }
    }

    public func materializeImage(pngData: Data, suggestedFileName: String) throws -> URL {
        try Self.materializeSync(
            pngData: pngData,
            suggestedFileName: suggestedFileName,
            in: baseDirectory
        )
    }

    public func materializeText(
        plainText: String,
        rtfData: Data?,
        suggestedFileName: String
    ) throws -> URL {
        let sessionDir = try Self.makeSessionDirectory(in: baseDirectory)
        if let rtfData, !rtfData.isEmpty {
            let safeName = PasteboardCodec.sanitizeFileName(
                suggestedFileName,
                defaultBase: "Snippet",
                requiredExtension: "rtf"
            )
            let fileURL = sessionDir.appendingPathComponent(safeName, isDirectory: false)
            try rtfData.write(to: fileURL, options: .atomic)
            return fileURL
        } else {
            let safeName = PasteboardCodec.sanitizeFileName(
                suggestedFileName,
                defaultBase: "Snippet",
                requiredExtension: "txt"
            )
            let fileURL = sessionDir.appendingPathComponent(safeName, isDirectory: false)
            try Data(plainText.utf8).write(to: fileURL, options: .atomic)
            return fileURL
        }
    }

    public func materializeWebloc(url: URL, title: String?) throws -> URL {
        let sessionDir = try Self.makeSessionDirectory(in: baseDirectory)
        let rawBase = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? title!
            : (url.host ?? "Link")
        let safeName = PasteboardCodec.sanitizeFileName(
            rawBase,
            defaultBase: "Link",
            requiredExtension: "webloc"
        )
        let plist: [String: String] = ["URL": url.absoluteString]
        let plistData = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        let fileURL = sessionDir.appendingPathComponent(safeName, isDirectory: false)
        try plistData.write(to: fileURL, options: .atomic)
        return fileURL
    }

    /// Removes only expired session subdirectories strictly inside `baseDirectory`.
    public func sweepExpired(now: Date = Date()) {
        let fm = FileManager.default
        let rootPath = baseDirectory.standardizedFileURL.path
        guard let children = try? fm.contentsOfDirectory(
            at: baseDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: []
        ) else {
            return
        }

        for child in children {
            let childPath = child.standardizedFileURL.path
            guard childPath.hasPrefix(rootPath + "/") else { continue }
            let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let timestamp = values?.contentModificationDate ?? values?.creationDate ?? Date.distantPast
            if now.timeIntervalSince(timestamp) >= retentionInterval {
                try? fm.removeItem(at: child)
            }
        }
    }

    /// Removes all cached entries strictly inside `baseDirectory`.
    public func clearAll() {
        let fm = FileManager.default
        let rootPath = baseDirectory.standardizedFileURL.path
        guard let children = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) else {
            return
        }
        for child in children {
            let childPath = child.standardizedFileURL.path
            guard childPath.hasPrefix(rootPath + "/") else { continue }
            try? fm.removeItem(at: child)
        }
    }

    /// Synchronous materialization helper used by `DragPayloadBuilder.prepareDragOut` immediately
    /// before `beginDraggingSession` so Chrome, Slack, Discord, and Electron get a real `.fileURL`.
    nonisolated public static func materializeSync(
        pngData: Data,
        suggestedFileName: String,
        in directory: URL
    ) throws -> URL {
        let sessionDir = try makeSessionDirectory(in: directory)
        let safeName = PasteboardCodec.sanitizeFileName(
            suggestedFileName,
            defaultBase: "Image",
            requiredExtension: "png"
        )
        let fileURL = sessionDir.appendingPathComponent(safeName, isDirectory: false)
        try pngData.write(to: fileURL, options: .atomic)
        return fileURL
    }

    nonisolated private static func makeSessionDirectory(in root: URL) throws -> URL {
        let sessionDir = root
            .standardizedFileURL
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        return sessionDir
    }

    nonisolated private static func defaultBaseDirectory() -> URL {
        if HeadlessRuntime.isHeadless() {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("QuickShelfHeadlessDragTemp", isDirectory: true)
                .standardizedFileURL
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("com.quickshelf.QuickShelf", isDirectory: true)
            .appendingPathComponent("DragTemp", isDirectory: true)
            .standardizedFileURL
    }
}
