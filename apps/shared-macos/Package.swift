// swift-tools-version: 5.9
import PackageDescription

// Settings and live session status shared by the menu-bar controller and the
// streaming helper. They run as separate processes and exchange these values
// as small JSON files in ~/Library/Application Support/monitorOS.
let package = Package(
    name: "MonitorOSShared",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "MonitorOSShared",
            targets: ["MonitorOSShared"]
        )
    ],
    targets: [
        .target(
            name: "MonitorOSShared",
            path: "Sources/MonitorOSShared"
        ),
        .testTarget(
            name: "MonitorOSSharedTests",
            dependencies: ["MonitorOSShared"]
        )
    ]
)
