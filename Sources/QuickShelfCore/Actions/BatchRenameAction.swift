import Foundation

public enum BatchRenameAction {
    /// Generates a dry-run preview plan with APFS case-insensitive collision detection (allowing case-only self-renames and intra-batch swaps).
    public static func preview(
        items: [ShelfItem],
        rule: BatchRenameRule,
        fileManager: FileManager = .default
    ) -> [BatchRenamePreviewRow] {
        var candidates: [(itemID: ShelfItemID, originalURL: URL, proposedURL: URL, isInvalidName: Bool)] = []
        candidates.reserveCapacity(items.count)

        var fileIndex = 0
        for item in items {
            guard case .file(let payload) = item.payload else { continue }
            let originalURL = payload.url.standardizedFileURL
            let directory = originalURL.deletingLastPathComponent()
            let isPlainDir = QuickActionHelpers.isRegularDirectory(url: originalURL, fileManager: fileManager)
            let parts = QuickActionHelpers.splitFileName(originalURL.lastPathComponent, isPlainDirectory: isPlainDir)

            let proposedName = buildProposedName(
                stem: parts.stem,
                extensionWithDot: parts.extensionWithDot,
                rule: rule,
                sequenceIndex: fileIndex
            )
            fileIndex += 1

            let validName = isValidFilename(proposedName, expectedExtensionWithDot: parts.extensionWithDot)
            let proposedURL = validName
                ? directory.appendingPathComponent(proposedName, isDirectory: originalURL.hasDirectoryPath)
                : directory.appendingPathComponent(proposedName.isEmpty ? "_" : proposedName, isDirectory: false)

            candidates.append((item.id, originalURL, proposedURL, !validName))
        }

        // Case-insensitive APFS source set (items vacating their paths in this batch).
        let sourceKeys = Set(candidates.map { QuickActionHelpers.canonicalCaseInsensitiveKey(for: $0.originalURL) })

        // Count duplicate target keys within the batch (case-insensitive).
        var targetKeyCounts: [String: Int] = [:]
        for candidate in candidates {
            let key = QuickActionHelpers.canonicalCaseInsensitiveKey(for: candidate.proposedURL)
            targetKeyCounts[key, default: 0] += 1
        }

        return candidates.map { candidate in
            let sourceKey = QuickActionHelpers.canonicalCaseInsensitiveKey(for: candidate.originalURL)
            let targetKey = QuickActionHelpers.canonicalCaseInsensitiveKey(for: candidate.proposedURL)

            let duplicateInBatch = (targetKeyCounts[targetKey] ?? 0) > 1
            let existsOutsideBatch: Bool
            if candidate.isInvalidName || targetKey == sourceKey || sourceKeys.contains(targetKey) {
                existsOutsideBatch = false
            } else {
                existsOutsideBatch = QuickActionHelpers.fileExistsOrSymlink(
                    at: candidate.proposedURL,
                    fileManager: fileManager
                )
            }

            let hasConflict = candidate.isInvalidName || duplicateInBatch || existsOutsideBatch
            return BatchRenamePreviewRow(
                itemID: candidate.itemID,
                originalURL: candidate.originalURL,
                proposedURL: candidate.proposedURL,
                hasConflict: hasConflict
            )
        }
    }

    /// Executes a rename plan using a two-phase APFS-safe temporary staging rename with full atomic rollback on any failure.
    public static func execute(
        plan: [BatchRenamePreviewRow],
        fileManager: FileManager = .default
    ) async throws -> [(itemID: ShelfItemID, oldURL: URL, newURL: URL)] {
        guard !plan.isEmpty else {
            throw QuickActionError.noEligibleItems("No files in rename plan.")
        }

        let fmBox = SendableFileManagerBox(fileManager)

        let workTask = Task.detached(priority: .userInitiated) { () throws -> [(itemID: ShelfItemID, oldURL: URL, newURL: URL)] in
            try Task.checkCancellation()
            let fm = fmBox.fileManager

            // 1. Full pre-validation BEFORE mutating anything on disk.
            if let conflicting = plan.first(where: { $0.hasConflict }) {
                throw QuickActionError.operationFailed(
                    "Rename conflict detected for '\(conflicting.proposedURL.lastPathComponent)'."
                )
            }

            let sourceKeys = Set(plan.map { QuickActionHelpers.canonicalCaseInsensitiveKey(for: $0.originalURL) })
            var seenTargets: Set<String> = []

            for row in plan {
                try Task.checkCancellation()
                let oldURL = row.originalURL.standardizedFileURL
                let newURL = row.proposedURL.standardizedFileURL

                try QuickActionHelpers.validateReadableFile(at: oldURL, fileManager: fm)

                let proposedName = newURL.lastPathComponent
                guard isSafeExecutionFilename(proposedName) else {
                    throw QuickActionError.operationFailed("Invalid target filename: '\(proposedName)'.")
                }

                let targetKey = QuickActionHelpers.canonicalCaseInsensitiveKey(for: newURL)
                guard seenTargets.insert(targetKey).inserted else {
                    throw QuickActionError.operationFailed(
                        "Duplicate target filename in rename batch: '\(proposedName)'."
                    )
                }

                let sourceKey = QuickActionHelpers.canonicalCaseInsensitiveKey(for: oldURL)
                if targetKey != sourceKey && !sourceKeys.contains(targetKey) {
                    if QuickActionHelpers.fileExistsOrSymlink(at: newURL, fileManager: fm) {
                        throw QuickActionError.operationFailed(
                            "A file named '\(proposedName)' already exists at the destination."
                        )
                    }
                }
            }

            // Identify active rows where exact case-sensitive path changes (keeps `foo.png` -> `FOO.png` active!).
            let activeRows = plan.filter { row in
                row.originalURL.standardizedFileURL.path != row.proposedURL.standardizedFileURL.path
            }

            // 2. Phase 1: Stage every active item to a unique temporary sibling name on the same volume.
            var staged: [(row: BatchRenamePreviewRow, tempURL: URL)] = []
            staged.reserveCapacity(activeRows.count)

            for (index, row) in activeRows.enumerated() {
                if Task.isCancelled {
                    rollbackPhase1(staged, fileManager: fm)
                    throw QuickActionError.cancelled
                }

                let oldURL = row.originalURL.standardizedFileURL
                let parentDir = oldURL.deletingLastPathComponent()
                let tempName = ".quickshelf-rename-\(UUID().uuidString)-\(index)"
                let tempURL = parentDir.appendingPathComponent(tempName, isDirectory: oldURL.hasDirectoryPath)

                do {
                    try fm.moveItem(at: oldURL, to: tempURL)
                    staged.append((row, tempURL))
                } catch {
                    rollbackPhase1(staged, fileManager: fm)
                    throw QuickActionError.operationFailed(
                        "Failed to rename '\(oldURL.lastPathComponent)': \(error.localizedDescription)"
                    )
                }
            }

            // 3. Phase 2: Move every staged item from its temporary sibling name to its final target URL.
            var committed: [(row: BatchRenamePreviewRow, tempURL: URL)] = []
            committed.reserveCapacity(staged.count)

            for entry in staged {
                if Task.isCancelled {
                    rollbackPhase2And1(committed: committed, staged: staged, fileManager: fm)
                    throw QuickActionError.cancelled
                }

                let targetURL = entry.row.proposedURL.standardizedFileURL
                do {
                    try fm.moveItem(at: entry.tempURL, to: targetURL)
                    committed.append(entry)
                } catch {
                    rollbackPhase2And1(committed: committed, staged: staged, fileManager: fm)
                    throw QuickActionError.operationFailed(
                        "Failed to rename '\(entry.row.originalURL.lastPathComponent)' to '\(targetURL.lastPathComponent)': \(error.localizedDescription)"
                    )
                }
            }

            return plan.map { row in
                (itemID: row.itemID, oldURL: row.originalURL.standardizedFileURL, newURL: row.proposedURL.standardizedFileURL)
            }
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

    // MARK: - Private Helpers

    private static func buildProposedName(
        stem: String,
        extensionWithDot: String,
        rule: BatchRenameRule,
        sequenceIndex: Int
    ) -> String {
        let proposedStem: String

        switch rule {
        case .addPrefix(let prefix):
            let cleanPrefix = QuickActionHelpers.stripForbiddenPathCharacters(prefix)
            proposedStem = cleanPrefix + stem

        case .addSuffix(let suffix):
            let cleanSuffix = QuickActionHelpers.stripForbiddenPathCharacters(suffix)
            proposedStem = stem + cleanSuffix

        case .findAndReplace(let find, let replace, let caseSensitive):
            if find.isEmpty {
                proposedStem = stem
            } else {
                let cleanReplace = QuickActionHelpers.stripForbiddenPathCharacters(replace)
                let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
                proposedStem = stem.replacingOccurrences(of: find, with: cleanReplace, options: options)
            }

        case .sequential(let baseName, let startIndex, let zeroPadWidth):
            let cleanBase = QuickActionHelpers.stripForbiddenPathCharacters(baseName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let number = startIndex + sequenceIndex
            let width = max(1, zeroPadWidth)
            let formattedNumber = number >= 0
                ? String(format: "%0*d", width, number)
                : String(number)
            if cleanBase.isEmpty {
                proposedStem = formattedNumber
            } else if cleanBase.hasSuffix("_") || cleanBase.hasSuffix("-") || cleanBase.hasSuffix(" ") {
                proposedStem = "\(cleanBase)\(formattedNumber)"
            } else {
                proposedStem = "\(cleanBase)_\(formattedNumber)"
            }
        }

        let normalizedStem = QuickActionHelpers.stripForbiddenPathCharacters(proposedStem)
        let candidate = normalizedStem + extensionWithDot
        return candidate
    }

    private static func isValidFilename(_ name: String, expectedExtensionWithDot: String) -> Bool {
        guard isSafeExecutionFilename(name) else { return false }
        if !expectedExtensionWithDot.isEmpty {
            let stemLength = name.count - expectedExtensionWithDot.count
            if stemLength <= 0 {
                return false
            }
        }
        return true
    }

    private static func isSafeExecutionFilename(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else { return false }
        guard name.utf8.count <= 255 else { return false }
        for scalar in name.unicodeScalars {
            let v = scalar.value
            if v == 0 || v < 0x20 || v == 0x7F || scalar == "/" || scalar == ":" {
                return false
            }
        }
        return true
    }

    private static func rollbackPhase1(
        _ staged: [(row: BatchRenamePreviewRow, tempURL: URL)],
        fileManager: FileManager
    ) {
        for entry in staged.reversed() {
            let oldURL = entry.row.originalURL.standardizedFileURL
            if QuickActionHelpers.fileExistsOrSymlink(at: entry.tempURL, fileManager: fileManager) {
                try? fileManager.moveItem(at: entry.tempURL, to: oldURL)
            }
        }
    }

    private static func rollbackPhase2And1(
        committed: [(row: BatchRenamePreviewRow, tempURL: URL)],
        staged: [(row: BatchRenamePreviewRow, tempURL: URL)],
        fileManager: FileManager
    ) {
        // First undo every committed Phase 2 move back to its unique temporary name to free swapped destinations.
        for entry in committed.reversed() {
            let targetURL = entry.row.proposedURL.standardizedFileURL
            if QuickActionHelpers.fileExistsOrSymlink(at: targetURL, fileManager: fileManager) {
                try? fileManager.moveItem(at: targetURL, to: entry.tempURL)
            }
        }
        // Then restore every staged item back to its original URL.
        rollbackPhase1(staged, fileManager: fileManager)
    }
}
