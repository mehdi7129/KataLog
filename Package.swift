// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KataLog",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "KataLog", targets: ["KataLog"]),
        .executable(name: "katalog-cli", targets: ["KataLogCLI"])
    ],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0")],
    targets: [
        .target(name: "KataLogCore"),
        .executableTarget(name: "KataLog", dependencies: ["KataLogCore", .product(name: "Sparkle", package: "Sparkle")], resources: [.copy("Resources")],
                          swiftSettings: [.unsafeFlags(["-parse-as-library"])]),
        .executableTarget(name: "KataLogCLI", dependencies: ["KataLogCore"]),
        .testTarget(name: "KataLogCoreTests", dependencies: ["KataLogCore"]),
        .testTarget(name: "KataLogAppTests", dependencies: ["KataLog"])
    ]
)
