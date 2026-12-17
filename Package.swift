// swift-tools-version: 6.0
import PackageDescription

let modules = ["QoLCore", "InputKit", "DeskKit", "CareKit", "NotchKit", "FlowKit"]

let package = Package(
    name: "BigQoL",
    platforms: [.macOS(.v15)],
    products: [.executable(name: "BigQoL", targets: ["BigQoL"])],
    dependencies: modules.map { .package(path: "Packages/\($0)") },
    targets: [
        .executableTarget(
            name: "BigQoL",
            dependencies: modules.map { .product(name: $0, package: $0) },
            path: "App/Sources",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
