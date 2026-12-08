import CoreGraphics
import Foundation

@MainActor
public protocol ShelfPresenter: AnyObject {
    var shelfID: ShelfID { get }
    var currentFrame: CGRect { get }
    func showNear(origin: CGPoint)
    func closeImmediately()
    func flashValidationError(_ message: String)

    func updateForStoreChange()
    func clampToAvailableScreens(_ safeVisibleFrames: [CGRect])
    func setHidden(_ hidden: Bool)
    func dock(to edge: ShelfDockEdge, animated: Bool)
    func undock(animated: Bool)
}

public extension ShelfPresenter {
    func updateForStoreChange() {}
    func clampToAvailableScreens(_ safeVisibleFrames: [CGRect]) {}
    func setHidden(_ hidden: Bool) {}
    func dock(to edge: ShelfDockEdge, animated: Bool) {}
    func undock(animated: Bool) {}
}

@MainActor
public protocol ShelfPresenterFactory: AnyObject {
    func makePresenter(for store: ShelfStore) -> any ShelfPresenter
}

@MainActor
public final class ShelfManager: ShelfStoreDelegate {
    public private(set) var stores: [ShelfID: ShelfStore] = [:]
    public private(set) var orderedShelfIDs: [ShelfID] = []
    public var onShelvesCountChanged: ((Int) -> Void)?
    public var onShelfStoreChanged: ((ShelfStore) -> Void)?
    public var onShelfClosedWithSnapshot: ((ShelfSnapshot) -> Void)?

    private var configuration: ShelfConfiguration
    private let presenterFactory: (any ShelfPresenterFactory)?
    private var presenters: [ShelfID: any ShelfPresenter] = [:]

    public init(
        configuration: ShelfConfiguration = ShelfConfiguration(),
        presenterFactory: (any ShelfPresenterFactory)? = nil
    ) {
        self.configuration = configuration
        self.presenterFactory = presenterFactory
    }

    @discardableResult
    public func openShelf(
        reason: ShelfSpawnReason,
        cursorLocation: CGPoint,
        visibleFrame: CGRect,
        color: ShelfColor? = nil,
        customName: String? = nil,
        isPinned: Bool = false,
        id: ShelfID = UUID()
    ) -> ShelfStore {
        let maxShelves = max(1, configuration.maxSimultaneousShelves)
        while orderedShelfIDs.count >= maxShelves {
            guard let victimID = selectEvictionCandidate() else {
                // Never auto-evict pinned shelves.
                break
            }
            closeShelf(id: victimID)
        }

        let existingFrames = orderedShelfIDs.compactMap { presenters[$0]?.currentFrame }
        let origin = ShelfPositioner.computeOrigin(
            nearCursor: cursorLocation,
            panelSize: configuration.defaultPanelSize,
            visibleFrame: visibleFrame,
            existingFrames: existingFrames,
            cascadeOffset: configuration.cascadeOffset,
            edgeInset: configuration.screenEdgeInset
        )

        let resolvedID = stores[id] == nil ? id : UUID()
        let store = ShelfStore(
            id: resolvedID,
            spawnReason: reason,
            configuration: configuration,
            color: color ?? configuration.defaultColor,
            customName: customName,
            isPinned: isPinned
        )
        store.delegate = self
        stores[store.id] = store
        orderedShelfIDs.append(store.id)

        if let presenter = presenterFactory?.makePresenter(for: store) {
            presenters[store.id] = presenter
            presenter.showNear(origin: origin)
        }

        onShelvesCountChanged?(stores.count)
        return store
    }

    @discardableResult
    public func openShelf(
        from snapshot: ShelfSnapshot,
        cursorLocation: CGPoint,
        visibleFrame: CGRect,
        fileManager: FileManager = .default
    ) -> (store: ShelfStore, missingCount: Int) {
        var restoredPayloads: [ShelfItemPayload] = []
        restoredPayloads.reserveCapacity(snapshot.items.count)
        var missingCount = 0

        for itemSnapshot in snapshot.items {
            if let payload = itemSnapshot.restorePayload(fileManager: fileManager) {
                restoredPayloads.append(payload)
            } else {
                missingCount += 1
            }
        }

        let preservedID = stores[snapshot.id] == nil ? snapshot.id : UUID()
        let store = openShelf(
            reason: .restored,
            cursorLocation: cursorLocation,
            visibleFrame: visibleFrame,
            color: snapshot.color,
            customName: snapshot.customName,
            isPinned: snapshot.isPinned,
            id: preservedID
        )
        if !restoredPayloads.isEmpty {
            store.append(payloads: restoredPayloads)
        }
        return (store, missingCount)
    }

    public func updateConfiguration(_ configuration: ShelfConfiguration) {
        self.configuration = configuration
        for store in stores.values {
            store.updateConfiguration(configuration)
        }
    }

    public func store(for id: ShelfID) -> ShelfStore? {
        stores[id]
    }

    public func closeShelf(id: ShelfID) {
        let store = stores.removeValue(forKey: id)
        let presenter = presenters.removeValue(forKey: id)
        orderedShelfIDs.removeAll { $0 == id }

        guard store != nil || presenter != nil else {
            return
        }

        if let store {
            let snapshotItems = !store.items.isEmpty ? store.items : store.lastItemsBeforeAutoClose
            if !snapshotItems.isEmpty {
                let snapshot = ShelfSnapshot(store: store, itemsOverride: snapshotItems)
                onShelfClosedWithSnapshot?(snapshot)
            }
        }

        store?.delegate = nil
        if let store, store.state != .closing {
            store.requestClose()
        }
        presenter?.closeImmediately()
        onShelvesCountChanged?(stores.count)
    }

    public func closeAllShelves() {
        let ids = orderedShelfIDs
        for id in ids {
            closeShelf(id: id)
        }
    }

    public func presenter(for id: ShelfID) -> (any ShelfPresenter)? {
        presenters[id]
    }

    public func shelfStoreDidChange(_ store: ShelfStore) {
        presenters[store.id]?.updateForStoreChange()
        onShelfStoreChanged?(store)
    }

    public func shelfStoreDidRequestClose(_ store: ShelfStore) {
        closeShelf(id: store.id)
    }

    // MARK: - Pinned-Safe Eviction (P1-07)

    private func selectEvictionCandidate() -> ShelfID? {
        // Priority 1: oldest empty unpinned shelf
        if let emptyUnpinned = orderedShelfIDs.first(where: { id in
            guard let store = stores[id] else { return false }
            return !store.isPinned && store.items.isEmpty
        }) {
            return emptyUnpinned
        }
        // Priority 2: oldest populated unpinned shelf
        if let populatedUnpinned = orderedShelfIDs.first(where: { id in
            guard let store = stores[id] else { return false }
            return !store.isPinned
        }) {
            return populatedUnpinned
        }
        // Priority 3: never evict pinned shelves
        return nil
    }
}
