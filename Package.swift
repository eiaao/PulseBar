// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PulseBar",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .executable(name: "PulseBar", targets: ["PulseBar"]),
        .executable(name: "PulseBarCLI", targets: ["PulseBarCLI"]),
    ],
    dependencies: [
        // 只用来解压 Codex 的 .jsonl.zst 会话日志；系统没有可用的 zstd 接口。
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
        // 应用内更新：下载、校验、替换、重启。
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.1"),
    ],
    targets: [
        .executableTarget(name: "PulseBarCLI"),
        .testTarget(name: "PulseBarCLITests", dependencies: ["PulseBarCLI"]),
        .executableTarget(
            name: "PulseBar",
            dependencies: [.product(name: "libzstd", package: "zstd"), .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/PulseBar",
            // 词条；build_app.sh 另外放一份到 .app 的 Contents/Resources/i18n。
            resources: [.copy("../../Resources/i18n")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            // .app 里 Sparkle 放在 Contents/Frameworks。
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(
            name: "PulseBarTests",
            dependencies: ["PulseBar", .product(name: "libzstd", package: "zstd"), .product(name: "Sparkle", package: "Sparkle")],
            path: "Tests/PulseBarTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]),
    ]
)
