// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "RemoteAgyCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "RemoteAgyCore",
            targets: ["RemoteAgyCore"]
        )
    ],
    targets: [
        .target(
            name: "RemoteAgyCore"
        ),
        .testTarget(
            name: "RemoteAgyCoreTests",
            dependencies: ["RemoteAgyCore"]
        )
    ]
)
