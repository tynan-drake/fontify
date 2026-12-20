// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Fontify",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "FontifyCore",
            targets: ["FontifyCore"]
        ),
        .executable(
            name: "Fontify",
            targets: ["FontifyApp"]
        )
    ],
    targets: [
        .target(
            name: "FontifyCore",
            dependencies: [],
            path: "Sources/FontifyCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreText"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
                .linkedFramework("Accelerate")
            ]
        ),
        .executableTarget(
            name: "FontifyApp",
            dependencies: ["FontifyCore"],
            path: "Sources/FontifyApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon")
            ]
        ),
        .testTarget(
            name: "FontifyCoreTests",
            dependencies: ["FontifyCore"],
            path: "Tests/FontifyCoreTests",
            resources: [.copy("Fixtures")]
        )
    ]
)
