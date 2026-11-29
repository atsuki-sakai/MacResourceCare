// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MacResourceCare",
    defaultLocalization: "ja",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "CareCore", targets: ["CareCore"]),
        .executable(name: "MacResourceCare", targets: ["CareApp"]),
        .executable(name: "care-run", targets: ["CareRunner"]),
        .executable(name: "care-codex-hook", targets: ["CareCodexHook"])
    ],
    targets: [
        .target(name: "CareCore"),
        .executableTarget(name: "CareApp", dependencies: ["CareCore"]),
        .executableTarget(name: "CareRunner", dependencies: ["CareCore"]),
        .executableTarget(name: "CareCodexHook", dependencies: ["CareCore"]),
        .testTarget(name: "CareCoreTests", dependencies: ["CareCore"]),
        .testTarget(name: "CareAppTests", dependencies: ["CareCore", "CareApp"])
    ]
)
