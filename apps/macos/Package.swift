// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FusionMac",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "FusionCore", targets: ["FusionCore"]),
        .executable(name: "FusionMac", targets: ["FusionMac"]),
        .executable(name: "FusionProjectAccessFixture", targets: ["FusionProjectAccessFixture"]),
        .executable(name: "FusionTerminalBootstrap", targets: ["FusionTerminalBootstrap"]),
        .executable(name: "FusionLanguageServiceHelper", targets: ["FusionLanguageServiceHelper"]),
    ],
    dependencies: [
        .package(path: "TerminalSpike/renderer"),
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.5.0"),
        .package(url: "https://github.com/apple/swift-docc-plugin", exact: "1.4.3"),
        .package(url: "https://github.com/swiftlang/swift-docc-symbolkit", exact: "1.0.0"),
    ],
    targets: [
        .target(name: "FusionCore"),
        .target(name: "FusionNativeFileSupport"),
        .target(name: "FusionTerminalSupport"),
        .target(name: "FusionLanguageServiceProtocol"),
        .target(name: "FusionSourceKitBridge"),
        .executableTarget(name: "FusionLanguageServiceHelper", dependencies: ["FusionLanguageServiceProtocol", "FusionSourceKitBridge"]),
        .testTarget(name: "FusionLanguageServiceHelperTests", dependencies: ["FusionLanguageServiceHelper"]),
        .testTarget(name: "FusionLanguageServiceProtocolTests", dependencies: ["FusionLanguageServiceProtocol"]),
        .executableTarget(name: "FusionTerminalBootstrap", dependencies: ["FusionTerminalSupport"]),
        .executableTarget(name: "FusionMac", dependencies: ["FusionCore", "FusionTerminalSupport", "FusionNativeFileSupport", "FusionLanguageServiceProtocol",
            .product(name: "FusionTerminalRenderer", package: "renderer")],
            resources: [.process("Resources")]),
        .executableTarget(name: "FusionProjectAccessFixture"),
        .testTarget(name: "FusionCoreTests", dependencies: ["FusionCore"]),
        .testTarget(name: "FusionMacTests", dependencies: ["FusionMac", "FusionLanguageServiceProtocol"]),
        .testTarget(name: "FusionProjectAccessFixtureTests", dependencies: ["FusionProjectAccessFixture"]),
    ]
)
