// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Scanner",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Scanner", targets: ["Scanner"]),
    ],
    targets: [
        .target(
            name: "Scanner",
            path: "Sources/Scanner",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
        .testTarget(
            name: "ScannerTests",
            dependencies: ["Scanner"],
            path: "Tests/ScannerTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
    ]
)
