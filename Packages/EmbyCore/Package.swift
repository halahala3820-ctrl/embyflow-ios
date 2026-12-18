// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EmbyCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "EmbyCore",
            targets: ["EmbyCore"]
        )
    ],
    targets: [
        .target(
            name: "EmbyCore",
            path: "Sources/EmbyCore"
        ),
        .testTarget(
            name: "EmbyCoreTests",
            dependencies: ["EmbyCore"],
            path: "Tests/EmbyCoreTests"
        )
    ]
)
