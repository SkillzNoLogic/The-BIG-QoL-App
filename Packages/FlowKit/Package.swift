// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FlowKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "FlowKit", targets: ["FlowKit"])],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "FlowKit", dependencies: ["QoLCore"], swiftSettings: [.swiftLanguageMode(.v5), .enableUpcomingFeature("BareSlashRegexLiterals")]),
        .testTarget(name: "FlowKitTests", dependencies: ["FlowKit"], swiftSettings: [.swiftLanguageMode(.v5), .enableUpcomingFeature("BareSlashRegexLiterals")]),
    ]
)
