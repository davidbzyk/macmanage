// swift-tools-version:6.0
import PackageDescription

// Root manifest. Lets us `swift build` and `swift test` the entire workspace from the repo
// root without bootstrapping XcodeGen. For full app distribution (signing, notarization,
// hardened runtime) Xcode is still required — see project.yml + Scripts/README.md.

let package = Package(
    name: "MacManage",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "MacManage", targets: ["MacManage"]),
    ],
    dependencies: [
        .package(path: "Packages/Scanner"),
        .package(path: "Packages/Visualization"),
        .package(path: "Packages/Cleanup"),
    ],
    targets: [
        .executableTarget(
            name: "MacManage",
            dependencies: [
                .product(name: "Scanner", package: "Scanner"),
                .product(name: "Visualization", package: "Visualization"),
                .product(name: "Cleanup", package: "Cleanup"),
            ],
            path: "App",
            exclude: [
                "Info.plist",
                "MacManage.entitlements",
                "Tests",
                "Resources",
                // The app icon is compiled by Xcode; `swift run` builds a bare executable.
                "Assets.xcassets",
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
        .testTarget(
            name: "MacManageTests",
            dependencies: [
                "MacManage",
                .product(name: "Scanner", package: "Scanner"),
                .product(name: "Visualization", package: "Visualization"),
                .product(name: "Cleanup", package: "Cleanup"),
            ],
            path: "App/Tests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
                .enableUpcomingFeature("StrictConcurrency"),
            ]
        ),
    ]
)
