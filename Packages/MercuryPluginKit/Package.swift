// swift-tools-version: 6.0
import PackageDescription

// The plugin SDK, in its own package so it builds as one shared dynamic library: the app and
// every plugin bundle link this single copy. (A target inside the app's package would be linked
// statically, giving the app and each plugin their own, incompatible copies of the types.)
let package = Package(
    name: "MercuryPluginKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MercuryPluginKit", type: .dynamic, targets: ["MercuryPluginKit"]),
    ],
    targets: [
        // Library evolution: additions to the SDK don't break plugins built against an earlier one.
        .target(
            name: "MercuryPluginKit",
            exclude: ["README.md"],
            swiftSettings: [.unsafeFlags(["-enable-library-evolution"])]
        ),
    ]
)
