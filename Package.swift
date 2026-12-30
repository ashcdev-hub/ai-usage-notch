// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "AIUsageNotch",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AIUsageNotch", targets: ["AIUsageNotch"])
    ],
    targets: [
        .executableTarget(
            name: "AIUsageNotch",
            path: "Sources/AIUsageNotch"
        ),
        .testTarget(
            name: "AIUsageNotchTests",
            dependencies: ["AIUsageNotch"],
            path: "Tests/AIUsageNotchTests"
        )
    ]
)
