// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "TaildropSendManager",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "Manager", path: "Sources/Manager"),
        .testTarget(name: "TaildropSendManagerTests", dependencies: ["Manager"], path: "Tests/TaildropSendManagerTests"),
    ]
)
