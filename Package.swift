// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "recorder",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "RecorderCore"),
        .executableTarget(
            name: "recorder",
            dependencies: [
                "RecorderCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(name: "RecorderCoreTests", dependencies: ["RecorderCore"]),
    ]
)
