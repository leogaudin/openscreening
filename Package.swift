// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "OpenScreening",
    platforms: [.macOS(.v15)],
    products: [.library(name: "ScreeningKit", targets: ["ScreeningKit"])],
    targets: [
        // Made by engine/scripts/build-apple.sh.
        .binaryTarget(name: "OpenScreeningEngine", path: "engine/Build/OpenScreeningEngine.xcframework"),
        .target(name: "ScreeningKit", dependencies: ["OpenScreeningEngine"]),
        .testTarget(name: "ScreeningKitTests", dependencies: ["ScreeningKit"], exclude: ["tracks.mp4", "tracks.mkv"]),
    ]
)
