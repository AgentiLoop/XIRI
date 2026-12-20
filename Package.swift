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
        .target(
            name: "XIRI",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                // The CPU core is single-threaded; dynamic exclusivity checks on
                // its class properties cost about a third of emulation time.
                .unsafeFlags(["-enforce-exclusivity=unchecked"])
            ]
        ),
        .executableTarget(name: "XIRICommandLine", dependencies: ["XIRI"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "XIRITests", dependencies: ["XIRI"], path: "Tests/XIRITests")
    ]
)
