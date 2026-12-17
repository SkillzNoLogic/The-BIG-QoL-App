// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "InputKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "InputKit", targets: ["InputKit"])],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "InputKit", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "InputKitTests", dependencies: ["InputKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
