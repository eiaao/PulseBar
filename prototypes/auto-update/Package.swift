// swift-tools-version: 6.0
// 自动更新原型。只用测试标识 top.pulsebar.updatelab，不进正式的应用。
import PackageDescription

let package = Package(
    name: "UpdateLab",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.1")],
    targets: [
        .executableTarget(
            name: "UpdateLab",
            dependencies: [.product(name: "Sparkle", package: "Sparkle")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
    ]
)
