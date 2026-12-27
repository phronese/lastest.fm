// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LastestPlays",
    platforms: [.macOS(.v14)],
    products: [.library(name: "LastestPlays", targets: ["LastestPlays"])],
    targets: [
        .target(name: "LastestPlays"),
        .testTarget(name: "LastestPlaysTests", dependencies: ["LastestPlays"]),
    ]
)
