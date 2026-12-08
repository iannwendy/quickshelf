import AppKit
import Foundation

private final class PromiseCompletionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int

    init(expected: Int) {
        self.remaining = max(0, expected)
    }

    func decrementAndCheckFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard remaining > 0 else { return false }
        remaining -= 1
        return remaining == 0
    }
}

/// Manages off-main `NSFilePromiseReceiver` ingestion (Photos.app, Apple Mail, Safari/Chrome web images)
/// into isolated session directories with delayed-GC cleanup.
public final class FilePromiseCache: @unchecked Sendable {
    public static let shared = FilePromiseCache()

    public let operationQueue: OperationQueue
    public let baseDirectory: URL

    public init(baseDirectory: URL? = nil) {
        let queue = OperationQueue()
        queue.name = "com.quickshelf.file-promise-receiver"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.operationQueue = queue

        if let baseDirectory {
            self.baseDirectory = baseDirectory.standardizedFileURL
        } else {
            self.baseDirectory = Self.defaultBaseDirectory()
        }
    }

    public func makeDropSessionDirectory() throws -> URL {
        let sessionDir = baseDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        return sessionDir
    }

    public func receivePromises(
        _ receivers: [NSFilePromiseReceiver],
        onFileReceived: @escaping @MainActor (Result<FilePayload, Error>) -> Void,
        onAllCompleted: @escaping @MainActor () -> Void
    ) {
        guard !receivers.isEmpty else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    onAllCompleted()
                }
            }
            return
        }

        let sessionDir: URL
        do {
            sessionDir = try makeDropSessionDirectory()
        } catch {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    onFileReceived(.failure(error))
                    onAllCompleted()
                }
            }
            return
        }

        let expectedCount = receivers.reduce(0) { partial, receiver in
            partial + max(1, receiver.fileNames.count)
        }
        let counter = PromiseCompletionCounter(expected: expectedCount)
        let resolvedSessionPath = sessionDir.resolvingSymlinksInPath().standardizedFileURL.path
        let sessionPrefix = resolvedSessionPath.hasSuffix("/") ? resolvedSessionPath : (resolvedSessionPath + "/")

        for receiver in receivers {
            receiver.receivePromisedFiles(
                atDestination: sessionDir,
                options: [:],
                operationQueue: operationQueue
            ) { fileURL, error in
                let result: Result<FilePayload, Error>
                if let error {
                    result = .failure(error)
                } else {
                    let canonical = FilePayload.canonicalFileURL(from: fileURL)
                    let resolvedFilePath = canonical.resolvingSymlinksInPath().standardizedFileURL.path
                    if resolvedFilePath.hasPrefix(sessionPrefix)
                        && FileManager.default.fileExists(atPath: resolvedFilePath) {
                        let payload = PasteboardCodec.makeFilePayload(
                            url: URL(fileURLWithPath: resolvedFilePath),
                            fileManager: .default,
                            isTemporaryManaged: true
                        )
                        result = .success(payload)
                    } else {
                        result = .failure(
                            NSError(
                                domain: "com.quickshelf.FilePromiseCache",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "Promised file path escaped drop session directory or does not exist."]
                            )
                        )
                    }
                }

                let isFinished = counter.decrementAndCheckFinished()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        onFileReceived(result)
                        if isFinished {
                            onAllCompleted()
                        }
                    }
                }
            }
        }
    }

    /// Removes only expired promise session directories strictly inside `baseDirectory`.
    public func sweepExpired(olderThan: TimeInterval = 3600) {
        let fm = FileManager.default
        let rootPath = baseDirectory.standardizedFileURL.path
        let now = Date()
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
            if now.timeIntervalSince(timestamp) >= olderThan {
                try? fm.removeItem(at: child)
            }
        }
    }

    private static func defaultBaseDirectory() -> URL {
        if HeadlessRuntime.isHeadless() {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("QuickShelfHeadlessPromises", isDirectory: true)
                .standardizedFileURL
        }
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("com.quickshelf.QuickShelf", isDirectory: true)
            .appendingPathComponent("QuickShelfPromises", isDirectory: true)
            .standardizedFileURL
    }
}
