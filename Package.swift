// swift-tools-version: 6.1
import PackageDescription

let swift6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

let package = Package(
    name: "Friday",
    platforms: [.macOS(.v15)],
    dependencies: [
        // Pre-1.0: the API changes between minors.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", .upToNextMinor(from: "0.17.5")),
    ],
    targets: [
        // Pure logic with no platform or package dependencies, so it tests in seconds.
        .target(name: "FridayCore", swiftSettings: swift6),
        .executableTarget(
            name: "friday",
            dependencies: ["FridayCore", .product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: swift6
        ),
        // Command Line Tools ship no XCTest, so tests are a plain executable.
        .executableTarget(name: "fridaytests", dependencies: ["FridayCore"], swiftSettings: swift6),
    ]
)
