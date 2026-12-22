// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PulseBar",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "PulseBar", targets: ["PulseBar"]),
    ],
    dependencies: [
        // 只用来解压 Codex 的 .jsonl.zst 会话日志；系统没有可用的 zstd 接口。
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
    ],
    targets: [
        .executableTarget(
            name: "PulseBar",
            dependencies: [.product(name: "libzstd", package: "zstd")],
            path: "Sources/PulseBar",
            // 词条；build_app.sh 另外放一份到 .app 的 Contents/Resources/i18n。
            resources: [.copy("../../Resources/i18n")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]),
        .testTarget(
            name: "PulseBarTests",
            dependencies: ["PulseBar", .product(name: "libzstd", package: "zstd")],
            path: "Tests/PulseBarTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]),
    ]
)
