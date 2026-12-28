// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AIUsageBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "AIUsageBar", path: "Sources/AIUsageBar"),
        .testTarget(name: "AIUsageBarTests", dependencies: ["AIUsageBar"], path: "Tests/AIUsageBarTests"),
    ]
)
