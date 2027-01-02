// swift-tools-version: 6.0
// LCT for macOS - Swift Package Configuration

import PackageDescription

let package = Package(
    name: "LCTMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "LCTMac", targets: ["LCTMac"])
    ],
    dependencies: [
        // SQLite for data persistence
        .package(url: "https://github.com/stephencelis/SQLite.swift.git", from: "0.15.0"),
        // On-device Qwen3-ASR speech recognition (MLX, Apple Silicon)
        .package(url: "https://github.com/soniqo/speech-swift.git", exact: "0.0.30"),
        // Pin mlx-swift to 0.31.4: 0.31.5+ require Swift tools 6.3, but the CI
        // runners ship Swift 6.2. 0.31.4 (tools 5.12) builds on both toolchains.
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.4"),
    ],
    targets: [
        .executableTarget(
            name: "LCTMac",
            dependencies: [
                .product(name: "SQLite", package: "SQLite.swift"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Qwen3ASR", package: "speech-swift"),
                .product(name: "SpeechVAD", package: "speech-swift"),
                .product(name: "AudioCommon", package: "speech-swift")
            ],
            path: "LCTMac",
            exclude: ["AppStore", "LCTMac.entitlements", "Info.plist", "Resources"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "LCTMac/Info.plist"
                ])
            ]
        ),
        .testTarget(
            name: "LCTMacTests",
            dependencies: ["LCTMac"],
            path: "Tests/LCTMacTests"
        )
    ]
)
