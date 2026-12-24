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
            revision: "1bef7775852069ba6b7ccdd25fb626b33fb683ab"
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
