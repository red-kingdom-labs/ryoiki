// swift-tools-version: 6.2
// Copyright 2026 Duncan Hill
// SPDX-License-Identifier: Apache-2.0

import PackageDescription

let package = Package(
    name: "Ryoiki",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "ryoiki", targets: ["RyoikiCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
        .package(url: "https://github.com/dduan/TOMLDecoder.git", exact: "0.4.5"),
    ],
    targets: [
        .target(name: "RyoikiCore", dependencies: ["TOMLDecoder"]),
        .executableTarget(
            name: "RyoikiCLI",
            dependencies: [
                "RyoikiCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
        ),
        .testTarget(name: "RyoikiCoreTests", dependencies: ["RyoikiCore"]),
        .testTarget(name: "RyoikiCLITests", dependencies: ["RyoikiCLI"]),
    ],
)
