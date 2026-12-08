import Darwin
import Dispatch
import Foundation

/// Thread-safe, non-actor-isolated box managing `DispatchSourceFileSystemObject` handles.
/// Keeping creation, `setCancelHandler`, `setEventHandler`, and cancellation strictly outside
/// `@MainActor` prevents Swift 6 from inserting implicit main-thread isolation assertions on
/// background `DispatchSource` callbacks, and allows `deinit` to release all FDs safely.
private final class DirectoryWatchBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private let queue = DispatchQueue(
        label: "com.quickshelf.file-availability-monitor",
        qos: .utility
    )

    func watchedDirectories() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return Set(sources.keys)
    }

    func contains(_ directory: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sources[directory] != nil
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return sources.count
    }

    @discardableResult
    func startWatching(
        directory: String,
        maxLimit: Int,
        onEvent: @escaping @Sendable (String) -> Void
    ) -> Bool {
        lock.lock()
        if sources[directory] != nil || sources.count >= maxLimit {
            lock.unlock()
            return false
        }
        lock.unlock()

        let fd = Darwin.open(directory, O_EVTONLY)
        guard fd >= 0 else {
            return false
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .revoke],
            queue: queue
        )
        source.setCancelHandler {
            Darwin.close(fd)
        }
        source.setEventHandler {
            onEvent(directory)
        }

        lock.lock()
        if sources[directory] != nil || sources.count >= maxLimit {
            lock.unlock()
            source.cancel()
            source.resume()
            return false
        }
        sources[directory] = source
        lock.unlock()

        source.resume()
        return true
    }

    func removeAndCancel(directory: String) {
        lock.lock()
        let source = sources.removeValue(forKey: directory)
        lock.unlock()
        source?.cancel()
    }

    func cancelAll() {
        lock.lock()
        let active = Array(sources.values)
        sources.removeAll()
        lock.unlock()
        for source in active {
            source.cancel()
        }
    }
}

@MainActor
public final class FileAvailabilityMonitor {
    public static let maxWatchedDirectories = 32
    public var onDirectoryChanged: (@MainActor (_ directoryPath: String) -> Void)?
    public private(set) var activeFileDescriptorCount: Int = 0

    private let debounceNanoseconds: UInt64
    private let watchBox = DirectoryWatchBox()
    private var pendingDebounceTasks: [String: Task<Void, Never>] = [:]

    public init(debounceInterval: TimeInterval = 0.15) {
        let clamped = max(0.01, debounceInterval)
        self.debounceNanoseconds = UInt64(clamped * 1_000_000_000)
    }

    deinit {
        watchBox.cancelAll()
    }

    /// Watches unique parent directories of `urls` using `O_EVTONLY` `DispatchSourceFileSystemObject`,
    /// strictly capped at `<= 32` open file descriptors. Every FD is closed strictly via `cancelHandler`.
    public func updateWatchedFileURLs(_ urls: [URL]) {
        var uniqueDirs: [String] = []
        var seenDirs = Set<String>()

        for url in urls where url.isFileURL {
            let parentURL = FilePayload.canonicalFileURL(from: url).deletingLastPathComponent()
            let dirPath = FilePayload.canonicalDedupPath(for: parentURL)
            guard !dirPath.isEmpty else { continue }
            if seenDirs.insert(dirPath).inserted {
                uniqueDirs.append(dirPath)
                if uniqueDirs.count >= Self.maxWatchedDirectories {
                    break
                }
            }
        }

        let desiredSet = Set(uniqueDirs)
        let currentDirs = watchBox.watchedDirectories()

        for removedDir in currentDirs where !desiredSet.contains(removedDir) {
            pendingDebounceTasks.removeValue(forKey: removedDir)?.cancel()
            watchBox.removeAndCancel(directory: removedDir)
        }

        for dir in uniqueDirs {
            guard !watchBox.contains(dir) else { continue }
            guard watchBox.count() < Self.maxWatchedDirectories else { break }

            watchBox.startWatching(directory: dir, maxLimit: Self.maxWatchedDirectories) { [weak self] changedDir in
                Task { @MainActor [weak self] in
                    self?.scheduleDebouncedNotification(for: changedDir)
                }
            }
        }

        activeFileDescriptorCount = watchBox.count()
    }

    public func stopAll() {
        for task in pendingDebounceTasks.values {
            task.cancel()
        }
        pendingDebounceTasks.removeAll()
        watchBox.cancelAll()
        activeFileDescriptorCount = 0
    }

    private func scheduleDebouncedNotification(for directoryPath: String) {
        guard watchBox.contains(directoryPath) else { return }
        pendingDebounceTasks[directoryPath]?.cancel()
        let delay = debounceNanoseconds
        pendingDebounceTasks[directoryPath] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.watchBox.contains(directoryPath) else {
                return
            }
            self.pendingDebounceTasks.removeValue(forKey: directoryPath)
            self.onDirectoryChanged?(directoryPath)
        }
    }
}
