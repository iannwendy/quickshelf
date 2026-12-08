import Foundation

private struct PersistedShelfHistory: Codable {
    var recentShelves: [ShelfSnapshot]
    var pinnedShelves: [ShelfSnapshot]
}

@MainActor
public final class ShelfHistoryStore {
    public private(set) var recentShelves: [ShelfSnapshot] = []
    public private(set) var pinnedShelves: [ShelfSnapshot] = []
    public var maxRecentCount: Int {
        didSet {
            let clamped = max(0, maxRecentCount)
            if clamped != maxRecentCount {
                maxRecentCount = clamped
                return
            }
            if trimRecentShelves() {
                persist()
                onChange?()
            }
        }
    }
    public var onChange: (() -> Void)?

    private let storageURL: URL?

    public init(storageURL: URL? = nil, maxRecentCount: Int = 10) {
        self.maxRecentCount = max(0, maxRecentCount)
        if let storageURL {
            self.storageURL = storageURL
        } else if HeadlessRuntime.isHeadless() {
            // Never touch ~/Library/Application Support/QuickShelf in automated tests.
            self.storageURL = nil
        } else {
            self.storageURL = Self.defaultStorageURL()
        }
        loadFromDisk()
        _ = trimRecentShelves()
    }

    public func recordClosedShelf(_ snapshot: ShelfSnapshot) {
        guard !snapshot.items.isEmpty else {
            return
        }
        guard maxRecentCount > 0 else {
            return
        }

        recentShelves.removeAll { existing in
            existing.id == snapshot.id || existing.contentSignature == snapshot.contentSignature
        }
        recentShelves.insert(snapshot, at: 0)
        _ = trimRecentShelves()
        persist()
        onChange?()
    }

    public func upsertPinnedShelf(_ snapshot: ShelfSnapshot) {
        if let index = pinnedShelves.firstIndex(where: { $0.id == snapshot.id }) {
            pinnedShelves[index] = snapshot
        } else {
            pinnedShelves.append(snapshot)
        }
        persist()
        onChange?()
    }

    public func removePinnedShelf(id: ShelfID) {
        let before = pinnedShelves.count
        pinnedShelves.removeAll { $0.id == id }
        guard pinnedShelves.count != before else { return }
        persist()
        onChange?()
    }

    public func removeRecentShelf(id: ShelfID) {
        let before = recentShelves.count
        recentShelves.removeAll { $0.id == id }
        guard recentShelves.count != before else { return }
        persist()
        onChange?()
    }

    public func clearRecentShelves() {
        guard !recentShelves.isEmpty else { return }
        recentShelves.removeAll()
        persist()
        onChange?()
    }

    public func latestRecentShelf() -> ShelfSnapshot? {
        recentShelves.first
    }

    // MARK: - Persistence Helpers

    @discardableResult
    private func trimRecentShelves() -> Bool {
        if maxRecentCount == 0 {
            guard !recentShelves.isEmpty else { return false }
            recentShelves.removeAll()
            return true
        }
        guard recentShelves.count > maxRecentCount else {
            return false
        }
        recentShelves = Array(recentShelves.prefix(maxRecentCount))
        return true
    }

    private func loadFromDisk() {
        guard let storageURL,
              let data = try? Data(contentsOf: storageURL) else {
            return
        }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let decoded = try? isoDecoder.decode(PersistedShelfHistory.self, from: data) {
            self.recentShelves = decoded.recentShelves
            self.pinnedShelves = decoded.pinnedShelves
            return
        }
        if let decoded = try? JSONDecoder().decode(PersistedShelfHistory.self, from: data) {
            self.recentShelves = decoded.recentShelves
            self.pinnedShelves = decoded.pinnedShelves
        }
    }

    private func persist() {
        guard let storageURL else { return }
        let payload = PersistedShelfHistory(
            recentShelves: recentShelves,
            pinnedShelves: pinnedShelves
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }
        let parentDir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try? data.write(to: storageURL, options: .atomic)
    }

    private static func defaultStorageURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("QuickShelf", isDirectory: true)
            .appendingPathComponent("history.json", isDirectory: false)
    }
}
