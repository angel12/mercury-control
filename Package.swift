// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MercuryControl",
    platforms: [.macOS(.v15)],
    targets: [
        // Pure, testable logic: status state machine, (later) command parsing and matching.
        .target(name: "MercuryCore"),
        // The menu-bar app: overlay, permissions, hotkey, audio, accessibility.
        .executableTarget(
            name: "MercuryControl",
            dependencies: ["MercuryCore"]
        ),
        .testTarget(
            name: "MercuryCoreTests",
            dependencies: ["MercuryCore"]
        ),
    ]
)
