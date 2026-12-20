// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XIRI",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "XIRI", targets: ["XIRI"]),
        .executable(name: "xiri", targets: ["XIRICommandLine"])
    ],
    targets: [
        .target(name: "XIRI", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "XIRICommandLine", dependencies: ["XIRI"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "XIRITests", dependencies: ["XIRI"], path: "Tests/XIRITests")
    ]
)
