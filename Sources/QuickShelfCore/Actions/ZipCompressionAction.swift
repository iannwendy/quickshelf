import Foundation

public enum ZipCompressionAction {
    /// Compresses shelf items into a collision-safe `.zip` archive using native `/usr/bin/ditto` off `@MainActor`.
    public static func compress(
        items: [ShelfItem],
        archiveBaseName: String? = nil,
        destinationDirectory: URL? = nil
    ) async throws -> QuickActionResult {
        guard !items.isEmpty else {
            throw QuickActionError.noEligibleItems("No items selected to compress.")
        }

        let workTask = Task.detached(priority: .userInitiated) { () async throws -> QuickActionResult in
            try Task.checkCancellation()
            let fm = FileManager.default

            // Pre-validate all file-backed items before staging anything.
            for item in items {
                if case .file(let payload) = item.payload {
                    try QuickActionHelpers.validateReadableFile(at: payload.url, fileManager: fm)
                }
            }

            let destDir = try QuickActionHelpers.defaultOutputDirectory(
                for: items,
                explicit: destinationDirectory,
                fileManager: fm
            )

            // Single real disk file or folder fast path (no unnecessary file copies).
            if items.count == 1, case .file(let singleFile) = items[0].payload {
                let sourceURL = singleFile.url.standardizedFileURL
                let isDir = QuickActionHelpers.isRegularDirectory(url: sourceURL, fileManager: fm)
                    || QuickActionHelpers.isPackage(url: sourceURL)
                let inferredBase: String
                if let explicitName = archiveBaseName?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !explicitName.isEmpty {
                    inferredBase = explicitName
                } else if isDir {
                    inferredBase = sourceURL.lastPathComponent
                } else {
                    let stem = sourceURL.deletingPathExtension().lastPathComponent
                    inferredBase = stem.isEmpty ? sourceURL.lastPathComponent : stem
                }

                let outputURL = QuickActionHelpers.uniqueOutputURL(
                    in: destDir,
                    baseName: inferredBase,
                    fileExtension: "zip",
                    fileManager: fm
                )

                // For directories/packages, `--keepParent` preserves the folder root inside the archive.
                // For a single file, omit `--keepParent` so the enclosing parent folder name is never leaked.
                try await runDitto(
                    sourceURL: sourceURL,
                    outputURL: outputURL,
                    keepParent: isDir,
                    fileManager: fm
                )

                return QuickActionResult(
                    title: "Compressed 1 item to \(outputURL.lastPathComponent)",
                    outputURLs: [outputURL]
                )
            }

            // Multi-item or virtual payload path: stage into a clean temporary directory so
            // internal temp UUID paths never leak into the resulting archive.
            let requestedBase: String
            if let explicitName = archiveBaseName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitName.isEmpty {
                requestedBase = explicitName
            } else if items.count == 1 {
                requestedBase = items[0].title
            } else {
                requestedBase = "Archive"
            }

            let outputURL = QuickActionHelpers.uniqueOutputURL(
                in: destDir,
                baseName: requestedBase,
                fileExtension: "zip",
                fileManager: fm
            )

            let stagingRoot = fm.temporaryDirectory.appendingPathComponent(
                "QuickShelfZip-\(UUID().uuidString)",
                isDirectory: true
            )
            let archiveFolderName = QuickActionHelpers.sanitizeBaseName(
                outputURL.deletingPathExtension().lastPathComponent,
                fallback: "Archive"
            )
            let stagingFolder = stagingRoot.appendingPathComponent(archiveFolderName, isDirectory: true)
            try fm.createDirectory(at: stagingFolder, withIntermediateDirectories: true)
            defer {
                try? fm.removeItem(at: stagingRoot)
            }

            var reservedNames: Set<String> = []
            var singleStagedFileURL: URL?

            for item in items {
                try Task.checkCancellation()
                let stagedURL = try stageItem(
                    item,
                    into: stagingFolder,
                    reservedLowercasedNames: &reservedNames,
                    fileManager: fm
                )
                if items.count == 1 {
                    singleStagedFileURL = stagedURL
                }
            }

            try Task.checkCancellation()

            if items.count == 1, let singleStagedFileURL {
                try await runDitto(
                    sourceURL: singleStagedFileURL,
                    outputURL: outputURL,
                    keepParent: false,
                    fileManager: fm
                )
            } else {
                try await runDitto(
                    sourceURL: stagingFolder,
                    outputURL: outputURL,
                    keepParent: true,
                    fileManager: fm
                )
            }

            let label = items.count == 1 ? "1 item" : "\(items.count) items"
            return QuickActionResult(
                title: "Compressed \(label) to \(outputURL.lastPathComponent)",
                outputURLs: [outputURL]
            )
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

    // MARK: - Private Staging & Process Execution

    private static func stageItem(
        _ item: ShelfItem,
        into directory: URL,
        reservedLowercasedNames: inout Set<String>,
        fileManager: FileManager
    ) throws -> URL {
        switch item.payload {
        case .file(let filePayload):
            let sourceURL = filePayload.url.standardizedFileURL
            let isPlainDir = QuickActionHelpers.isRegularDirectory(url: sourceURL, fileManager: fileManager)
            let parts = QuickActionHelpers.splitFileName(sourceURL.lastPathComponent, isPlainDirectory: isPlainDir)
            let ext = parts.extensionWithDot.hasPrefix(".")
                ? String(parts.extensionWithDot.dropFirst())
                : parts.extensionWithDot
            let targetURL = QuickActionHelpers.uniqueOutputURL(
                in: directory,
                baseName: parts.stem,
                fileExtension: ext,
                reservedLowercasedNames: &reservedLowercasedNames,
                fileManager: fileManager
            )
            do {
                try fileManager.copyItem(at: sourceURL, to: targetURL)
            } catch {
                throw QuickActionError.operationFailed(
                    "Failed to stage '\(sourceURL.lastPathComponent)' for compression: \(error.localizedDescription)"
                )
            }
            return targetURL

        case .image(let imagePayload):
            let parts = QuickActionHelpers.splitFileName(imagePayload.suggestedFileName, isPlainDirectory: false)
            let targetURL = QuickActionHelpers.uniqueOutputURL(
                in: directory,
                baseName: parts.stem,
                fileExtension: "png",
                reservedLowercasedNames: &reservedLowercasedNames,
                fileManager: fileManager
            )
            do {
                try imagePayload.pngData.write(to: targetURL, options: .atomic)
            } catch {
                throw QuickActionError.operationFailed(
                    "Failed to stage image '\(imagePayload.suggestedFileName)': \(error.localizedDescription)"
                )
            }
            return targetURL

        case .text(let textPayload):
            let ext = textPayload.rtfData != nil ? "rtf" : "txt"
            let base = QuickActionHelpers.sanitizeBaseName(item.title, fallback: "Snippet", maxUTF8Bytes: 64)
            let targetURL = QuickActionHelpers.uniqueOutputURL(
                in: directory,
                baseName: base,
                fileExtension: ext,
                reservedLowercasedNames: &reservedLowercasedNames,
                fileManager: fileManager
            )
            do {
                let data = textPayload.rtfData ?? Data(textPayload.plainText.utf8)
                try data.write(to: targetURL, options: .atomic)
            } catch {
                throw QuickActionError.operationFailed(
                    "Failed to stage text snippet: \(error.localizedDescription)"
                )
            }
            return targetURL

        case .url(let urlPayload):
            let base = QuickActionHelpers.sanitizeBaseName(
                urlPayload.title ?? urlPayload.url.host ?? "Link",
                fallback: "Link",
                maxUTF8Bytes: 64
            )
            let targetURL = QuickActionHelpers.uniqueOutputURL(
                in: directory,
                baseName: base,
                fileExtension: "webloc",
                reservedLowercasedNames: &reservedLowercasedNames,
                fileManager: fileManager
            )
            let plist: [String: Any] = ["URL": urlPayload.url.absoluteString]
            do {
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: targetURL, options: .atomic)
            } catch {
                throw QuickActionError.operationFailed(
                    "Failed to stage link '\(base)': \(error.localizedDescription)"
                )
            }
            return targetURL
        }
    }

    private final class ProcessLifecycleBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func attach(_ process: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled {
                return false
            }
            self.process = process
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let running = process
            lock.unlock()
            if let running, running.isRunning {
                running.terminate()
            }
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    private static func runDitto(
        sourceURL: URL,
        outputURL: URL,
        keepParent: Bool,
        fileManager: FileManager
    ) async throws {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        var args = ["-c", "-k", "--sequesterRsrc"]
        if keepParent {
            args.append("--keepParent")
        }
        args.append(sourceURL.path)
        args.append(outputURL.path)
        process.arguments = args

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        let box = ProcessLifecycleBox()

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard box.attach(process) else {
                        continuation.resume(throwing: QuickActionError.cancelled)
                        return
                    }

                    process.terminationHandler = { terminatedProcess in
                        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                        let stderrText = String(data: stderrData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                        if box.isCancelled {
                            continuation.resume(throwing: QuickActionError.cancelled)
                            return
                        }

                        if terminatedProcess.terminationStatus == 0 {
                            continuation.resume(returning: ())
                        } else {
                            let detail = stderrText.isEmpty
                                ? "ditto exited with status \(terminatedProcess.terminationStatus)"
                                : stderrText
                            continuation.resume(throwing: QuickActionError.operationFailed(detail))
                        }
                    }

                    do {
                        try process.run()
                    } catch {
                        process.terminationHandler = nil
                        continuation.resume(
                            throwing: QuickActionError.operationFailed(
                                "Failed to launch /usr/bin/ditto: \(error.localizedDescription)"
                            )
                        )
                    }
                }
            } onCancel: {
                box.cancel()
            }
        } catch {
            try? fileManager.removeItem(at: outputURL)
            if error is CancellationError || box.isCancelled {
                throw QuickActionError.cancelled
            }
            throw error
        }

        if Task.isCancelled {
            try? fileManager.removeItem(at: outputURL)
            throw QuickActionError.cancelled
        }
    }
}
