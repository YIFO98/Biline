// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Biline",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BilineCore", targets: ["BilineCore"]),
        .executable(name: "Biline", targets: ["Biline"]),
    ],
    targets: [
        .target(
            name: "BilineCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Security"),
                .linkedFramework("Speech"),
                .linkedFramework("AppKit"),
            ]
        ),
        .executableTarget(
            name: "Biline",
            dependencies: ["BilineCore"],
            linkerSettings: [
                .linkedFramework("AVKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "BilineCoreTests",
            dependencies: ["BilineCore"]
        ),
        .testTarget(
            name: "BilineWindowTests",
            dependencies: ["Biline", "BilineCore"]
        ),
    ]
)
