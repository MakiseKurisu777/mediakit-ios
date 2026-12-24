// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "LocalPlayerEngine",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "LocalPlayerEngine", type: .dynamic, targets: ["LocalPlayerEngine"])
    ],
    dependencies: [
        .package(url: "https://github.com/superuser404notfound/AetherEngine", exact: "7.86.0")
    ],
    targets: [
        .target(
            name: "LocalPlayerEngine",
            dependencies: [
                .product(name: "AetherEngine", package: "AetherEngine")
            ]
        )
    ]
)
