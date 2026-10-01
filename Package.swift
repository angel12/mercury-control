// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryControl",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.4"),
    ],
    targets: [
        // Pure, testable logic: status state machine, (later) command parsing and matching.
        .target(name: "MercuryCore"),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: [
                "MercuryCore",
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore"]
        ),
    ]
)
