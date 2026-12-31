// swift-tools-version: 6.4

import PackageDescription

let settings: [SwiftSetting] = [.swiftLanguageMode(.v6), .strictMemorySafety(), .enableUpcomingFeature("InternalImportsByDefault"), .enableUpcomingFeature("NonisolatedNonsendingByDefault")]

let package = Package(
    name: "swift-executors",
    platforms: [.macOS("27.0"), .iOS("27.0"), .tvOS("27.0"), .visionOS("27.0")],
    products: [
        .library(name: "Executors", targets: ["Executors"]),
        .library(name: "Events", targets: ["Events"]),
    ],
    dependencies: [.package(url: "https://github.com/414141x0/swift-sync.git", .upToNextMinor(from: "0.2.1"))],
    targets: [
        // Threads, and the few calls into Swift's runtime. There are no pointers in the header.
        .target(name: "CExecutors"),
        .target(name: "Executors", dependencies: ["CExecutors", .product(name: "Sync", package: "swift-sync")], swiftSettings: settings),
        // What the kernel tells about files, signals and processes. It doesn't need the threads above.
        .target(name: "CEvents"),
        .target(name: "Events", dependencies: ["CEvents", .product(name: "Sync", package: "swift-sync")], swiftSettings: settings + [.enableExperimentalFeature("SafeInteropWrappers")]),
        .executableTarget(name: "ExecutorBench", dependencies: ["Executors", .product(name: "Sync", package: "swift-sync")], swiftSettings: settings),
        .testTarget(name: "ExecutorsTests", dependencies: ["Executors", .product(name: "Sync", package: "swift-sync")], swiftSettings: settings),
        .testTarget(name: "EventsTests", dependencies: ["Events"], swiftSettings: [.swiftLanguageMode(.v6)]),
    ]
)
