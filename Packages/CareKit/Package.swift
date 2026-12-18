// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CareKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "CareKit", targets: ["CareKit"]),
        // The root helper for Fan Control. The app bundle carries it in Contents/MacOS; it is installed only after a click.
        .executable(name: "qol-fan-helper", targets: ["qol-fan-helper"]),
    ],
    dependencies: [.package(path: "../QoLCore")],
    targets: [
        .target(name: "CareKit", dependencies: ["QoLCore", "FanHelperCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Pure logic shared by the app and the helper: protocol, validation, watchdog. No SMC writes, no UI.
        .target(name: "FanHelperCore", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "qol-fan-helper", dependencies: ["FanHelperCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "CareKitTests", dependencies: ["CareKit", "FanHelperCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
