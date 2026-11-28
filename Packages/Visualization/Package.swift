// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Visualization",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Visualization", targets: ["Visualization"]),
    ],
    dependencies: [
        .package(path: "../Scanner"),
    ],
    targets: [
        .target(
            name: "Visualization",
            dependencies: ["Scanner"],
            path: "Sources/Visualization",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
        .testTarget(
            name: "VisualizationTests",
            dependencies: ["Visualization", "Scanner"],
            path: "Tests/VisualizationTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
    ]
)
