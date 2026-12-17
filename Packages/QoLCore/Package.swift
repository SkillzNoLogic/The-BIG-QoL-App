// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QoLCore",
    platforms: [.macOS(.v15)],
    products: [.library(name: "QoLCore", targets: ["QoLCore"])],
    targets: [
        .target(name: "QoLCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "QoLCoreTests", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
