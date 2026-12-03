// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "IDisplayHelper",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(
            name: "idisplay-helper",
            targets: ["IDisplayHelper"]
        )
    ],
    dependencies: [
        .package(path: "../shared-macos")
    ],
    targets: [
        .target(name: "IDisplayWire"),
        .target(
            name: "CGVirtualDisplayPrivate",
            path: "Sources/CGVirtualDisplayPrivate",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("Cocoa"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "IDisplayCapture",
            dependencies: ["CGVirtualDisplayPrivate", "IDisplayWire"],
            path: "Sources/IDisplayCapture",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Metal"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .executableTarget(
            name: "IDisplayHelper",
            dependencies: [
                "IDisplayCapture", "IDisplayWire",
                .product(name: "IDisplayShared", package: "shared-macos")
            ],
            path: "Sources/IDisplayHelper",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ColorSync"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("IOKit"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("VideoToolbox")
            ]
        ),
        .testTarget(
            name: "IDisplayCaptureTests",
            dependencies: ["IDisplayCapture"]
        ),
        .testTarget(
            name: "IDisplayHelperTests",
            dependencies: ["IDisplayHelper", "IDisplayWire"]
        )
    ]
)
