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
            revision: "7f2e6a569662f741c40edd878c1c4d85bc6316c4"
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
