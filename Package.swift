// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "macos-smartcard-walkaway",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "ithelp-smartcard-guard", targets: ["SmartCardGuard"]),
    ],
    targets: [
        .executableTarget(
            name: "SmartCardGuard",
            path: "src",
            sources: ["SmartCardGuard.swift"]
        ),
    ]
)
