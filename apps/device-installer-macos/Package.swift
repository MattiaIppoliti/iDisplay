// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IDisplayUninstaller",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "idisplay-uninstaller",
            targets: ["IDisplayUninstaller"]
        )
    ],
    targets: [
        .executableTarget(
            name: "IDisplayUninstaller",
            path: "Sources/IDisplayUninstaller",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        )
    ]
)
