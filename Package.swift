// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuickShelf",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "QuickShelfCore",
            targets: ["QuickShelfCore"]
        ),
        .library(
            name: "QuickShelfUI",
            targets: ["QuickShelfUI"]
        ),
        .executable(
            name: "QuickShelfApp",
            targets: ["QuickShelfApp"]
        )
    ],
    targets: [
        .target(
            name: "QuickShelfCore"
        ),
        .target(
            name: "QuickShelfUI",
            dependencies: ["QuickShelfCore"]
        ),
        .executableTarget(
            name: "QuickShelfApp",
            dependencies: ["QuickShelfCore", "QuickShelfUI"]
        ),
        .testTarget(
            name: "QuickShelfCoreTests",
            dependencies: ["QuickShelfCore"]
        ),
        .testTarget(
            name: "QuickShelfUITests",
            dependencies: ["QuickShelfCore", "QuickShelfUI"]
        )
    ]
)
