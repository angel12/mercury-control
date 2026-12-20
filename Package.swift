// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryControl",
    platforms: [.macOS(.v15)],
    products: [
        // Each plugin is its own dynamic library; scripts/build-app.sh wraps it into
        // Contents/PlugIns/<Name>.mercuryplugin. The app never links one.
        .library(name: "AeroSpacePlugin", type: .dynamic, targets: ["AeroSpacePlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.4"),
        // The plugin SDK: the only module a plugin may import (see its Package.swift).
        .package(path: "Packages/MercuryPluginKit"),
    ],
    targets: [
        // Pure, testable logic: status state machine, command parsing and matching.
        .target(name: "MercuryCore", dependencies: [.product(name: "MercuryPluginKit", package: "MercuryPluginKit")]),
        // AeroSpace window-manager control, as a plugin: depends on the SDK only.
        .target(
            name: "AeroSpacePlugin",
            dependencies: [.product(name: "MercuryPluginKit", package: "MercuryPluginKit")],
            path: "Sources/Plugins/AeroSpace",
            exclude: ["Info.plist"]
        ),
        .executableTarget(name: "MercuryLlamaGuard"),
        .target(name: "MercuryMCPKit"),
        .executableTarget(name: "MercuryMCP", dependencies: ["MercuryMCPKit"]),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: [
                "MercuryCore", "MercuryMCPKit",
                .product(name: "MercuryPluginKit", package: "MercuryPluginKit"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            // The SDK dylib ships in Contents/Frameworks. Must be set at link time: there's no
            // header room to add it to the binary afterwards.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
        ),
        // The app target's own logic (the plugin registry), tested with fake plugins.
        .testTarget(
            name: "MercuryControlTests",
            dependencies: ["MercuryControl", "MercuryCore", "MercuryMCPKit", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
        ),
        .testTarget(
            name: "AeroSpacePluginTests",
            dependencies: ["AeroSpacePlugin", "MercuryCore", .product(name: "MercuryPluginKit", package: "MercuryPluginKit")]
        ),
    ]
)
