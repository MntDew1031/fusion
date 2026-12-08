// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FusionTerminalRenderer",
    platforms: [.macOS(.v14)],
    products: [.library(name: "FusionTerminalRenderer", targets: ["FusionTerminalRenderer"])],
    dependencies: [
        .package(path: ".build-deps/SwiftTerm"),
        .package(url: "https://github.com/apple/swift-argument-parser", exact: "1.5.0"),
        .package(url: "https://github.com/apple/swift-docc-plugin", exact: "1.4.3"),
        .package(url: "https://github.com/swiftlang/swift-docc-symbolkit", exact: "1.0.0")
    ],
    targets: [
        .target(name: "FusionTerminalRenderer", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")]),
        .testTarget(name: "FusionTerminalRendererTests", dependencies: ["FusionTerminalRenderer"])
    ],
    swiftLanguageModes: [.v5]
)
