// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Replay",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../../Packages/LastestEngine"),
        .package(path: "../../Packages/LastestCounts"),
        .package(path: "../../Packages/LastfmClient"),
    ],
    targets: [
        .executableTarget(name: "Replay", dependencies: ["LastestEngine", "LastestCounts", "LastfmClient"],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
    ]
)
