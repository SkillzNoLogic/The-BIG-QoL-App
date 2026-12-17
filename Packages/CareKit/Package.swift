// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CareKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "CareKit", targets: ["CareKit"])],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "CareKit", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "CareKitTests", dependencies: ["CareKit"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
