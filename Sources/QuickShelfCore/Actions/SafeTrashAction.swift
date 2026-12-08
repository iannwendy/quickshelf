import Foundation

public enum SafeTrashAction {
    /// Safely moves file URLs to the macOS Trash off `@MainActor` using `FileManager.trashItem(at:resultingItemURL:)` ONLY.
    /// Never calls destructive `removeItem` on user files.
    public static func moveToTrash(
        urls: [URL],
        fileManager: FileManager = .default
    ) async throws -> [URL] {
        guard !urls.isEmpty else {
            throw QuickActionError.noEligibleItems("No files selected to move to Trash.")
        }

        let fmBox = SendableFileManagerBox(fileManager)

        let workTask = Task.detached(priority: .userInitiated) { () throws -> [URL] in
            try Task.checkCancellation()
            let fm = fmBox.fileManager
            let standardizedURLs = urls.map(\.standardizedFileURL)

            // Pre-validate headless temp-dir confinement and file existence before trashing any item.
            let enforceHeadlessTempGuard = HeadlessRuntime.isHeadless()
            for url in standardizedURLs {
                try Task.checkCancellation()
                guard url.isFileURL else {
                    throw QuickActionError.fileNotFound(url)
                }
                if enforceHeadlessTempGuard && !isInsideAllowedTemporaryDirectory(url, fileManager: fm) {
                    throw QuickActionError.operationFailed(
                        "Refusing to trash non-temporary path '\(url.path)' in headless mode."
                    )
                }
                guard QuickActionHelpers.fileExistsOrSymlink(at: url, fileManager: fm) else {
                    throw QuickActionError.fileNotFound(url)
                }
            }

            var trashedURLs: [URL] = []
            trashedURLs.reserveCapacity(standardizedURLs.count)

            for url in standardizedURLs {
                try Task.checkCancellation()
                var resultingNSURL: NSURL?
                do {
                    try fm.trashItem(at: url, resultingItemURL: &resultingNSURL)
                    if let trashedURL = resultingNSURL as URL? {
                        trashedURLs.append(trashedURL)
                    } else {
                        trashedURLs.append(url)
                    }
                } catch {
                    throw QuickActionError.operationFailed(
                        "Failed to move '\(url.lastPathComponent)' to Trash: \(error.localizedDescription)"
                    )
                }
            }

            return trashedURLs
        }

        do {
            return try await withTaskCancellationHandler {
                try await workTask.value
            } onCancel: {
                workTask.cancel()
            }
        } catch is CancellationError {
            throw QuickActionError.cancelled
        }
    }

    private static func isInsideAllowedTemporaryDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        guard url.isFileURL else { return false }

        let tempRoot = fileManager.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let normalizedTempRoot = tempRoot.hasSuffix("/") ? tempRoot : tempRoot + "/"
        let allowedRoots: Set<String> = [
            normalizedTempRoot,
            "/tmp/",
            "/private/tmp/",
            "/var/folders/",
            "/private/var/folders/"
        ]

        let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let parentResolvedPath = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedWithSlash = resolvedPath.hasSuffix("/") ? resolvedPath : resolvedPath + "/"
        let parentWithSlash = parentResolvedPath.hasSuffix("/") ? parentResolvedPath : parentResolvedPath + "/"

        let targetInside = allowedRoots.contains { root in
            resolvedPath.hasPrefix(root) && resolvedWithSlash != root
        }
        let parentInside = allowedRoots.contains { root in
            parentWithSlash.hasPrefix(root)
        }
        return targetInside && parentInside
    }
}
