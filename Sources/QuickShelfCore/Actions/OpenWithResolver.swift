import AppKit
import Foundation

public enum OpenWithResolver {
    /// Returns the strict intersection of installed macOS applications that can open ALL provided file URLs,
    /// preserving the preference order of `fileURLs[0]` with the default app surfaced first.
    @MainActor
    public static func commonApplications(for fileURLs: [URL]) -> [OpenWithApp] {
        guard !fileURLs.isEmpty else { return [] }

        let standardizedURLs = fileURLs.map(\.standardizedFileURL)
        guard standardizedURLs.allSatisfy(\.isFileURL) else { return [] }

        let workspace = NSWorkspace.shared

        // Collect applications for the first file in LaunchServices preference order.
        let firstRawApps = workspace.urlsForApplications(toOpen: standardizedURLs[0]).map(\.standardizedFileURL)
        guard !firstRawApps.isEmpty else { return [] }

        // Deduplicate first list while preserving order.
        var orderedFirstApps: [URL] = []
        var seenFirstKeys: Set<String> = []
        for appURL in firstRawApps {
            let key = QuickActionHelpers.canonicalCaseInsensitiveKey(for: appURL)
            if seenFirstKeys.insert(key).inserted {
                orderedFirstApps.append(appURL)
            }
        }

        // Strict intersection across all remaining files.
        var allowedKeys = seenFirstKeys
        for fileURL in standardizedURLs.dropFirst() {
            let candidateKeys = Set(
                workspace.urlsForApplications(toOpen: fileURL)
                    .map { QuickActionHelpers.canonicalCaseInsensitiveKey(for: $0) }
            )
            allowedKeys.formIntersection(candidateKeys)
            if allowedKeys.isEmpty {
                return []
            }
        }

        let commonAppURLs = orderedFirstApps.filter {
            allowedKeys.contains(QuickActionHelpers.canonicalCaseInsensitiveKey(for: $0))
        }
        guard !commonAppURLs.isEmpty else { return [] }

        let defaultAppKey = workspace.urlForApplication(toOpen: standardizedURLs[0])
            .map { QuickActionHelpers.canonicalCaseInsensitiveKey(for: $0) }

        var resolved: [OpenWithApp] = commonAppURLs.map { appURL in
            let key = QuickActionHelpers.canonicalCaseInsensitiveKey(for: appURL)
            let isDefault = (defaultAppKey != nil && key == defaultAppKey)
            return OpenWithApp(
                bundleURL: appURL,
                displayName: applicationDisplayName(for: appURL),
                isDefault: isDefault
            )
        }

        // Ensure default application appears first if present in the intersection.
        if let defaultIndex = resolved.firstIndex(where: \.isDefault), defaultIndex > 0 {
            let defaultApp = resolved.remove(at: defaultIndex)
            resolved.insert(defaultApp, at: 0)
        }

        return resolved
    }

    private static func applicationDisplayName(for appURL: URL) -> String {
        if let localized = try? appURL.resourceValues(forKeys: [.localizedNameKey]).localizedName,
           !localized.isEmpty {
            if localized.lowercased().hasSuffix(".app") {
                return String(localized.dropLast(4))
            }
            return localized
        }
        return appURL.deletingPathExtension().lastPathComponent
    }
}
