// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MendiSereniBrainKit",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "MendiSereniBrainKit", targets: ["MendiSereniBrainKit"])
    ],
    targets: [
        .target(name: "MendiSereniBrainKit"),
        .testTarget(name: "MendiSereniBrainKitTests", dependencies: ["MendiSereniBrainKit"])
    ]
)
