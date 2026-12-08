import CoreGraphics
import Foundation

@MainActor
public protocol ShelfPresenter: AnyObject {
    var shelfID: ShelfID { get }
    var currentFrame: CGRect { get }
    func showNear(origin: CGPoint)
    func closeImmediately()
    func flashValidationError(_ message: String)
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

    private let configuration: ShelfConfiguration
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
        visibleFrame: CGRect
    ) -> ShelfStore {
        let maxShelves = max(1, configuration.maxSimultaneousShelves)
        while orderedShelfIDs.count >= maxShelves, let oldestID = orderedShelfIDs.first {
            closeShelf(id: oldestID)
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

        let store = ShelfStore(spawnReason: reason, configuration: configuration)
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
        // Store state changes are observed directly by presenters or UI bindings.
    }

    public func shelfStoreDidRequestClose(_ store: ShelfStore) {
        closeShelf(id: store.id)
    }
}
