import Foundation

public enum ShelfSpawnReason: String, Codable, Sendable, Equatable {
    case shake
    case manual
    case notch
    case menuBar
    case hotkey
    case restored
}

public enum ShelfLifecycleState: Sendable, Equatable {
    case awaitingInitialDrop(reason: ShelfSpawnReason)
    case populated
    case closing
}

@MainActor
public protocol ShelfStoreDelegate: AnyObject {
    func shelfStoreDidChange(_ store: ShelfStore)
    func shelfStoreDidRequestClose(_ store: ShelfStore)
}

@MainActor
public final class ShelfStore {
    public let id: ShelfID
    public private(set) var configuration: ShelfConfiguration
    public private(set) var state: ShelfLifecycleState
    public private(set) var items: [ShelfItem]
    public weak var delegate: ShelfStoreDelegate?

    public private(set) var customName: String?
    public private(set) var color: ShelfColor
    public private(set) var isPinned: Bool
    public private(set) var dockEdge: ShelfDockEdge?

    /// Preserves items that were just cleared/dragged out when triggering an auto-close,
    /// allowing `ShelfManager` to record a Recent Shelf snapshot before disposal.
    internal private(set) var lastItemsBeforeAutoClose: [ShelfItem] = []

    public var displayTitle: String {
        if let custom = customName?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if items.isEmpty {
            return "Drop Files Here"
        }
        return ShelfItem.smartSummaryTitle(for: items)
    }

    public var totalFileSizeBytes: Int64 {
        items.reduce(into: Int64(0)) { total, item in
            if case .file(let filePayload) = item.payload, let bytes = filePayload.fileSizeBytes {
                total += bytes
            }
        }
    }

    public init(
        id: ShelfID = UUID(),
        spawnReason: ShelfSpawnReason,
        configuration: ShelfConfiguration = ShelfConfiguration(),
        color: ShelfColor? = nil,
        customName: String? = nil,
        isPinned: Bool = false
    ) {
        self.id = id
        self.configuration = configuration
        self.state = .awaitingInitialDrop(reason: spawnReason)
        self.items = []
        self.color = color ?? configuration.defaultColor
        let trimmedName = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customName = (trimmedName?.isEmpty == false) ? trimmedName : nil
        self.isPinned = isPinned
        self.dockEdge = nil
    }

    @discardableResult
    public func append(payloads: [ShelfItemPayload], addedAt: Date = Date()) -> [ShelfItem] {
        guard state != .closing, !payloads.isEmpty else {
            return []
        }

        var existingKeys = Set(items.map(\.contentKey))
        var inserted: [ShelfItem] = []
        inserted.reserveCapacity(payloads.count)

        for payload in payloads {
            let candidate = ShelfItem(payload: payload, addedAt: addedAt)
            if configuration.deduplicatePerShelf {
                guard existingKeys.insert(candidate.contentKey).inserted else {
                    continue
                }
            }
            items.append(candidate)
            inserted.append(candidate)
        }

        if !inserted.isEmpty {
            lastItemsBeforeAutoClose.removeAll(keepingCapacity: true)
            state = .populated
            delegate?.shelfStoreDidChange(self)
        }

        return inserted
    }

    @discardableResult
    public func removeItem(id: ShelfItemID) -> ShelfItem? {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return nil
        }

        let snapshotBeforeRemove = items
        let removed = items.remove(at: index)
        if state == .populated && items.isEmpty {
            if isPinned {
                lastItemsBeforeAutoClose.removeAll(keepingCapacity: true)
                state = .awaitingInitialDrop(reason: .manual)
                delegate?.shelfStoreDidChange(self)
            } else {
                lastItemsBeforeAutoClose = snapshotBeforeRemove
                state = .closing
                delegate?.shelfStoreDidChange(self)
                delegate?.shelfStoreDidRequestClose(self)
            }
        } else {
            delegate?.shelfStoreDidChange(self)
        }
        return removed
    }

    public func removeItems(ids: [ShelfItemID]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let snapshotBeforeRemove = items
        let originalCount = items.count
        items.removeAll { idSet.contains($0.id) }
        guard items.count != originalCount else { return }

        if state == .populated && items.isEmpty {
            if isPinned {
                lastItemsBeforeAutoClose.removeAll(keepingCapacity: true)
                state = .awaitingInitialDrop(reason: .manual)
                delegate?.shelfStoreDidChange(self)
            } else {
                lastItemsBeforeAutoClose = snapshotBeforeRemove
                state = .closing
                delegate?.shelfStoreDidChange(self)
                delegate?.shelfStoreDidRequestClose(self)
            }
        } else {
            delegate?.shelfStoreDidChange(self)
        }
    }

    public func clearAll(keepOpen: Bool = false) {
        guard !items.isEmpty else {
            // If state was .awaitingInitialDrop and clearAll() is called, remain open unless requestClose() is called.
            return
        }

        let snapshotBeforeClear = items
        items.removeAll()
        if keepOpen || isPinned {
            lastItemsBeforeAutoClose.removeAll(keepingCapacity: true)
            state = .awaitingInitialDrop(reason: .manual)
            delegate?.shelfStoreDidChange(self)
        } else if state == .populated {
            lastItemsBeforeAutoClose = snapshotBeforeClear
            state = .closing
            delegate?.shelfStoreDidChange(self)
            delegate?.shelfStoreDidRequestClose(self)
        } else {
            delegate?.shelfStoreDidChange(self)
        }
    }

    public func setCustomName(_ name: String?) {
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (cleaned?.isEmpty == false) ? cleaned : nil
        guard normalized != customName else { return }
        customName = normalized
        delegate?.shelfStoreDidChange(self)
    }

    public func setColor(_ color: ShelfColor) {
        guard color != self.color else { return }
        self.color = color
        delegate?.shelfStoreDidChange(self)
    }

    public func setPinned(_ pinned: Bool) {
        guard pinned != self.isPinned else { return }
        self.isPinned = pinned
        delegate?.shelfStoreDidChange(self)
    }

    public func setDockEdge(_ edge: ShelfDockEdge?) {
        guard edge != self.dockEdge else { return }
        self.dockEdge = edge
        delegate?.shelfStoreDidChange(self)
    }

    public func replaceFileURL(
        itemID: ShelfItemID,
        newURL: URL,
        fileManager: FileManager = .default
    ) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else {
            return
        }
        let existing = items[index]
        guard case .file(let oldPayload) = existing.payload else {
            return
        }
        let updatedPayload = PasteboardCodec.makeFilePayload(
            url: newURL,
            fileManager: fileManager,
            isTemporaryManaged: oldPayload.isTemporaryManaged
        )
        items[index] = ShelfItem(
            id: existing.id,
            payload: .file(updatedPayload),
            addedAt: existing.addedAt,
            availability: .available
        )
        delegate?.shelfStoreDidChange(self)
    }

    /// Revalidates all `.file` items using a symlink-safe (`lstat` / `attributesOfItem`) check.
    /// Returns the IDs of items whose backing paths no longer exist on disk.
    @discardableResult
    public func revalidateFiles(
        fileManager: FileManager = .default,
        removeMissing: Bool = false
    ) -> [ShelfItemID] {
        guard state != .closing else { return [] }

        var missingIDs: [ShelfItemID] = []
        var didChange = false

        for index in items.indices {
            guard case .file(let filePayload) = items[index].payload else {
                continue
            }
            let exists = Self.fileEntryExists(atPath: filePayload.url.path, fileManager: fileManager)
            if !exists {
                missingIDs.append(items[index].id)
                if !removeMissing {
                    let target: ShelfItemAvailability = .missing(reason: "File not found")
                    if items[index].availability != target {
                        items[index].availability = target
                        didChange = true
                    }
                }
            } else if items[index].availability != .available {
                items[index].availability = .available
                didChange = true
            }
        }

        if removeMissing && !missingIDs.isEmpty {
            removeItems(ids: missingIDs)
        } else if didChange {
            delegate?.shelfStoreDidChange(self)
        }

        return missingIDs
    }

    public func markItemMissing(id: ShelfItemID, reason: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return
        }
        items[index].availability = .missing(reason: reason)
        delegate?.shelfStoreDidChange(self)
    }

    public func markItemAvailable(id: ShelfItemID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return
        }
        items[index].availability = .available
        delegate?.shelfStoreDidChange(self)
    }

    /// Called when an empty shake-spawned shelf finishes its grace window with no drop.
    public func handleEmptyGraceTimeout() {
        guard configuration.autoDismissEmptyShelf,
              case .awaitingInitialDrop(reason: .shake) = state,
              items.isEmpty,
              !isPinned else {
            return
        }
        state = .closing
        delegate?.shelfStoreDidChange(self)
        delegate?.shelfStoreDidRequestClose(self)
    }

    /// Called when user explicitly dismisses the shelf (close button / Esc / Close All).
    public func requestClose() {
        guard state != .closing else {
            return
        }
        state = .closing
        delegate?.shelfStoreDidChange(self)
        delegate?.shelfStoreDidRequestClose(self)
    }

    internal func updateConfiguration(_ configuration: ShelfConfiguration) {
        self.configuration = configuration
    }

    /// Symlink-safe existence check: returns `true` for regular files, directories, valid symlinks,
    /// AND dangling/broken symlinks (via `attributesOfItem(atPath:)` / `lstat`).
    nonisolated public static func fileEntryExists(
        atPath path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        if fileManager.fileExists(atPath: path) {
            return true
        }
        return (try? fileManager.attributesOfItem(atPath: path)) != nil
    }
}
