// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Cleanup",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Cleanup", targets: ["Cleanup"]),
    ],
    dependencies: [
        .package(path: "../Scanner"),
    ],
    targets: [
        .target(
            name: "Cleanup",
            dependencies: ["Scanner"],
            path: "Sources/Cleanup",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
        .testTarget(
            name: "CleanupTests",
            dependencies: ["Cleanup", "Scanner"],
            path: "Tests/CleanupTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
    ]
)
