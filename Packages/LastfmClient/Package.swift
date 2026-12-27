// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LastfmClient",
    platforms: [.macOS(.v14)],
    products: [.library(name: "LastfmClient", targets: ["LastfmClient"])],
    targets: [
        .target(name: "LastfmClient"),
        .testTarget(name: "LastfmClientTests", dependencies: ["LastfmClient"]),
    ]
)
