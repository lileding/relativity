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
    dependencies: [
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui.git", exact: "2.4.1")
    ],
    targets: [
        .target(
            name: "RelativityCore",
            dependencies: [
                .product(name: "MarkdownUI", package: "swift-markdown-ui")
            ],
            resources: [.copy("Transcript")]
        ),
        .testTarget(
            name: "RelativityCoreTests",
            dependencies: ["RelativityCore"]
        )
    ]
)
