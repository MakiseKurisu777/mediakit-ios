// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "LocalPlayerEngine",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "LocalPlayerEngine", type: .dynamic, targets: ["LocalPlayerEngine"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/MakiseKurisu777/AetherEngine-mediaKit",
            revision: "d8c6be124cd0be46dee2b0f3e810b291d52e530d"
        )
    ],
    targets: [
        .target(
            name: "LocalPlayerEngine",
            dependencies: [
                .product(name: "AetherEngine", package: "AetherEngine-mediaKit")
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
