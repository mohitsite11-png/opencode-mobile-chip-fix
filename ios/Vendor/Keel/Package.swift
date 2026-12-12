// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Keel",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "Keel", targets: ["Keel"]),
        .library(name: "KeelCore", targets: ["KeelCore"]),
        .executable(name: "keel", targets: ["keel-cli"]),
    ],
    targets: [
        .target(
            name: "Keel",
            path: "Sources/Keel"
        ),
        .target(
            name: "KeelCore",
            dependencies: ["Keel"],
            path: "Sources/KeelCore"
        ),
        .executableTarget(
            name: "keel-cli",
            dependencies: ["Keel", "KeelCore"],
            path: "Sources/keel-cli"
        ),
        .testTarget(
            name: "KeelTests",
            dependencies: ["Keel", "KeelCore"],
            path: "Tests/KeelTests"
        ),
    ]
)
