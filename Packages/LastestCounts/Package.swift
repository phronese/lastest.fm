// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LastestCounts",
    platforms: [.macOS(.v14)],
    products: [.library(name: "LastestCounts", targets: ["LastestCounts"])],
    targets: [
        .target(name: "LastestCounts"),
        .testTarget(name: "LastestCountsTests", dependencies: ["LastestCounts"]),
    ]
)
