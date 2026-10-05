// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryControl",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.4"),
    ],
    targets: [
        // The plugin SDK: the only module a plugin may import. No dependencies, so it can later
        // ship as the one shared framework that runtime-loaded plugin bundles link against.
        .target(name: "MercuryPluginKit", exclude: ["README.md"]),
        // Pure, testable logic: status state machine, command parsing and matching.
        .target(name: "MercuryCore", dependencies: ["MercuryPluginKit"]),
        // AeroSpace window-manager control, as a plugin: depends on the SDK only.
        .target(name: "AeroSpacePlugin", dependencies: ["MercuryPluginKit"], path: "Sources/Plugins/AeroSpace"),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: [
                "MercuryCore",
                "MercuryPluginKit",
                "AeroSpacePlugin",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore", "MercuryPluginKit"]
        ),
        .testTarget(
            name: "AeroSpacePluginTests",
            dependencies: ["AeroSpacePlugin", "MercuryCore", "MercuryPluginKit"]
        ),
    ]
)
