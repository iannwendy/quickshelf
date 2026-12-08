import Foundation

public enum ShelfSpawnReason: Sendable, Equatable {
    case shake
    case manual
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
    public let configuration: ShelfConfiguration
    public private(set) var state: ShelfLifecycleState
    public private(set) var items: [ShelfItem]
    public weak var delegate: ShelfStoreDelegate?

    public init(
        id: ShelfID = UUID(),
        spawnReason: ShelfSpawnReason,
        configuration: ShelfConfiguration = ShelfConfiguration()
    ) {
        self.id = id
        self.configuration = configuration
        self.state = .awaitingInitialDrop(reason: spawnReason)
        self.items = []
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

        let removed = items.remove(at: index)
        if state == .populated && items.isEmpty {
            state = .closing
            delegate?.shelfStoreDidChange(self)
            delegate?.shelfStoreDidRequestClose(self)
        } else {
            delegate?.shelfStoreDidChange(self)
        }
        return removed
    }

    public func removeItems(ids: [ShelfItemID]) {
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        let originalCount = items.count
        items.removeAll { idSet.contains($0.id) }
        guard items.count != originalCount else { return }

        if state == .populated && items.isEmpty {
            state = .closing
            delegate?.shelfStoreDidChange(self)
            delegate?.shelfStoreDidRequestClose(self)
        } else {
            delegate?.shelfStoreDidChange(self)
        }
    }

    public func clearAll() {
        guard !items.isEmpty else {
            // If state was .awaitingInitialDrop and clearAll() is called, remain open unless requestClose() is called.
            return
        }

        items.removeAll()
        if state == .populated {
            state = .closing
            delegate?.shelfStoreDidChange(self)
            delegate?.shelfStoreDidRequestClose(self)
        } else {
            delegate?.shelfStoreDidChange(self)
        }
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
        guard case .awaitingInitialDrop(reason: .shake) = state, items.isEmpty else {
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
}
