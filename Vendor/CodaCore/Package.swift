// swift-tools-version: 6.1
import PackageDescription

// MediaKit 内置的 CodaCore（来自 MakiseKurisu777/ferry，AGPL-3.0-or-later）。
// 只保留 iOS / iPadOS 需要的 CodaCore 库；macOS 专属的 Sparkle、CodaObjC、
// 启动器与测试目标已裁掉，相关源码整体包在 #if os(macOS) 内，不影响 iOS 编译。
let package = Package(
    name: "CodaCore",
    defaultLocalization: "zh-Hans",
    platforms: [.macOS("15.0"), .iOS("16.0")],
    products: [
        .library(name: "CodaCore", targets: ["CodaCore"]),
    ],
    targets: [
        .target(
            name: "CodaCore",
            path: "Sources/Coda",
            exclude: ["Resources"],
            resources: [
                .copy("Features/Home/QishuiModeIcons"),
                .copy("Core/API/QishuiVerificationAssets"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
