// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Scanner",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Scanner", targets: ["Scanner"]),
    ],
    targets: [
        // removefile(3) for Swift: SDKs before macOS 27 don't export it through `Darwin`.
        .target(name: "CRemoveFile", path: "Sources/CRemoveFile"),
        .target(
            name: "Scanner",
            dependencies: ["CRemoveFile"],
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
