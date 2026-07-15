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
        // Dependency-free test runner (Command Line Tools has no XCTest/swift-testing).
        // Run with: swift run RecorderTests
        .executableTarget(name: "RecorderTests", dependencies: ["RecorderCore"]),
    ]
)
