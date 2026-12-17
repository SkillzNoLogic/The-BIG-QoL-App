// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotchKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "NotchKit", targets: ["NotchKit"])],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "NotchKit", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "NotchKitTests", dependencies: ["NotchKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
