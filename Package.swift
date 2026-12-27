// swift-tools-version: 6.4

import PackageDescription

let settings: [SwiftSetting] = [.swiftLanguageMode(.v6), .strictMemorySafety(), .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("NonisolatedNonsendingByDefault")]

let package = Package(
    name: "swift-executors",
    platforms: [.macOS("27.0"), .iOS("27.0"), .tvOS("27.0"), .visionOS("27.0")],
    products: [.library(name: "Executors", targets: ["Executors"])],
    targets: [
        // Threads, and the few calls into Swift's runtime. There are no pointers in the header.
        .target(name: "CExecutors"),
        .target(name: "Executors", dependencies: ["CExecutors"], swiftSettings: settings),
        .executableTarget(name: "ExecutorBench", dependencies: ["Executors"], swiftSettings: settings),
        .testTarget(name: "ExecutorsTests", dependencies: ["Executors"], swiftSettings: settings),
    ]
)
