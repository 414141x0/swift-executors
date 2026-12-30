// swift-tools-version: 6.4

import Foundation
import PackageDescription

let hasLocalSync = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("swift-sync")
        .path
)

let settings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .strictMemorySafety(),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableExperimentalFeature("Lifetimes"),
]

let package = Package(
    name: "swift-executors",
    platforms: [.macOS("27.0"), .iOS("27.0"), .tvOS("27.0"), .visionOS("27.0")],
    products: [.library(name: "Executors", targets: ["Executors"])],
    dependencies: [
        hasLocalSync
            ? .package(path: "../swift-sync")
            : .package(url: "https://github.com/414141x0/swift-sync.git", branch: "main"),
    ],
    targets: [
        // Threads, and the few calls into Swift's runtime. There are no pointers in the header.
        .target(name: "CExecutors"),
        .target(
            name: "Executors",
            dependencies: ["CExecutors", .product(name: "Sync", package: "swift-sync")],
            swiftSettings: settings
        ),
        .executableTarget(name: "ExecutorBench", dependencies: ["Executors"], swiftSettings: settings),
        .testTarget(
            name: "ExecutorsTests",
            dependencies: ["Executors", .product(name: "Sync", package: "swift-sync")],
            swiftSettings: settings
        ),
    ]
)
