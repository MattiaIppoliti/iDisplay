// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IDisplayController",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "idisplay-controller",
            targets: ["IDisplayController"]
        )
    ],
    dependencies: [
        .package(path: "../shared-macos")
    ],
    targets: [
        .executableTarget(
            name: "IDisplayController",
            dependencies: [
                .product(name: "IDisplayShared", package: "shared-macos")
            ],
            path: "Sources/IDisplayController",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        // Tests the executable target directly; SwiftPM renames its entry
        // point so the test bundle can link it.
        .testTarget(
            name: "IDisplayControllerTests",
            dependencies: ["IDisplayController"]
        )
    ]
)
