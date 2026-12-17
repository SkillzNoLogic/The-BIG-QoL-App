// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DeskKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "DeskKit", targets: ["DeskKit"])],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "DeskKit", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "DeskKitTests", dependencies: ["DeskKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
