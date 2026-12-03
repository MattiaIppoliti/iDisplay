// swift-tools-version: 5.9
import PackageDescription

// Settings and live session status shared by the menu-bar controller and the
// streaming helper. They run as separate processes and exchange these values
// as small JSON files in ~/Library/Application Support/iDisplay.
let package = Package(
    name: "IDisplayShared",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "IDisplayShared",
            targets: ["IDisplayShared"]
        )
    ],
    targets: [
        .target(
            name: "IDisplayShared",
            path: "Sources/IDisplayShared"
        ),
        .testTarget(
            name: "IDisplaySharedTests",
            dependencies: ["IDisplayShared"]
        )
    ]
)
