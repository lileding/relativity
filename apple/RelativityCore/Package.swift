// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "RelativityCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "RelativityCore",
            targets: ["RelativityCore"]
        )
    ],
    targets: [
        .target(
            name: "RelativityCore",
            resources: [.copy("Transcript")]
        ),
        .testTarget(
            name: "RelativityCoreTests",
            dependencies: ["RelativityCore"]
        )
    ]
)
