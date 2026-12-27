// swift-tools-version: 6.0
import PackageDescription

// build.sh sets this when it has written Sources/ViewerCore/Generated/GeneratedKey.swift. Without it there is no shared
// API key in the app, and everything else is the same.
let hasSharedKey = Context.environment["LASTEST_SHARED_KEY"] == "1"

let package = Package(
    name: "LastestViewer",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(path: "../Packages/LastestPlays"),
        .package(path: "../Packages/LastestCounts"),
        .package(path: "../Packages/LastfmClient"),
        .package(path: "../Packages/LastestEngine"),
    ],
    targets: [
        // Everything without a user interface: reading a ledger, running the engine, deciding what to show.
        .target(name: "ViewerCore", dependencies: ["LastestPlays", "LastestCounts", "LastfmClient", "LastestEngine"],
                swiftSettings: hasSharedKey ? [.define("LASTEST_SHARED_KEY")] : [],
                linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "LastestApp", dependencies: ["ViewerCore"]),
        .testTarget(name: "ViewerCoreTests",
                    dependencies: ["ViewerCore", "LastestPlays", "LastestCounts", "LastfmClient", "LastestEngine"]),
        .testTarget(name: "LastestAppTests", dependencies: ["LastestApp", "ViewerCore"]),
    ]
)
