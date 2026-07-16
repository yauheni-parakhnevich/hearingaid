// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "hearingaid",
    platforms: [.macOS("14.4")],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        .target(name: "HearingAidCore"),
        .executableTarget(
            name: "hearingaid",
            dependencies: [
                "HearingAidCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            // Embedded manually via the -sectcreate linker flag below; exclude it
            // from SwiftPM's source/resource handling to avoid an "unhandled file" warning.
            exclude: ["Info.plist"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate",
                              "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist",
                              "-Xlinker", "Sources/hearingaid/Info.plist"])
            ]
        ),
        // Dependency-free test runner (Command Line Tools has no XCTest/swift-testing).
        // Run with: swift run HearingAidTests
        .executableTarget(name: "HearingAidTests", dependencies: ["HearingAidCore"]),
    ]
)
