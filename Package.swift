// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CodexManager",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "CodexManager", targets: ["CodexManager"])],
    targets: [
        .executableTarget(name: "CodexManager"),
        .testTarget(name: "CodexManagerTests", dependencies: ["CodexManager"])
    ]
)
