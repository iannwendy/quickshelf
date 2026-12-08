import Foundation

public enum HeadlessRuntime {
    /// Returns true if running under automated tests, CI, or explicit headless mode.
    public static func isHeadless(configuration: ShelfConfiguration? = nil) -> Bool {
        if configuration?.isHeadlessTesting == true {
            return true
        }
        let processInfo = ProcessInfo.processInfo
        if processInfo.environment["QUICKSHELF_HEADLESS_TEST"] == "1" {
            return true
        }
        if processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        let processName = processInfo.processName.lowercased()
        if processName.contains("xctest") || processName.contains("swiftpm-testing-helper") {
            return true
        }
        let args = CommandLine.arguments
        if args.contains("--e2e-lifecycle-probe")
            || args.contains("--render-visual-qa")
            || args.contains("--headless-idle-probe") {
            return true
        }
        return false
    }
}
