// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "OpenScreening",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScreeningKit", targets: ["ScreeningKit"]),
        .executable(name: "screening", targets: ["screening"]),
    ],
    targets: [
        .target(name: "ScreeningKit", resources: [.copy("Resources/player.html")]),
        .executableTarget(name: "screening", dependencies: ["ScreeningKit"]),
        .testTarget(name: "ScreeningKitTests", dependencies: ["ScreeningKit"]),
    ]
)
