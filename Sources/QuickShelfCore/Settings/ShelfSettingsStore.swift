import Foundation

@MainActor
public final class ShelfSettingsStore {
    public private(set) var settings: ShelfSettings
    public var onChange: ((ShelfSettings) -> Void)?

    private let userDefaults: UserDefaults
    private let key: String

    public init(userDefaults: UserDefaults = .standard, key: String = "com.quickshelf.settings.v2") {
        self.userDefaults = userDefaults
        self.key = key
        if let data = userDefaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(ShelfSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = ShelfSettings()
        }
    }

    public func update(_ mutate: (inout ShelfSettings) -> Void) {
        var next = settings
        mutate(&next)
        guard next != settings else { return }
        settings = next
        persist()
        onChange?(settings)
    }

    public func resetToDefaults() {
        let defaults = ShelfSettings()
        let changed = (defaults != settings)
        settings = defaults
        persist()
        if changed {
            onChange?(settings)
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(settings) {
            userDefaults.set(data, forKey: key)
        }
    }
}
