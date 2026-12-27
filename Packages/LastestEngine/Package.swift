// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LastestEngine",
    platforms: [.macOS(.v14)],
    products: [.library(name: "LastestEngine", targets: ["LastestEngine"])],
    dependencies: [
        .package(path: "../LastestPlays"),
        .package(path: "../LastestCounts"),
        .package(path: "../LastfmClient"),
    ],
    targets: [
        .target(name: "LastestEngine", dependencies: ["LastestPlays", "LastestCounts", "LastfmClient"],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "LastestEngineTests", dependencies: ["LastestEngine"],
                    exclude: ["Timelines"]),
    ]
)
