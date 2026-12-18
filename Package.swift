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
        // Pure decision logic: no AppKit, no CryptoTokenKit, no clock. Fully unit-tested.
        .target(name: "WalkAwayCore"),
        // macOS shell: token watcher, lock call, menu bar, status file.
        .executableTarget(name: "SmartCardGuard", dependencies: ["WalkAwayCore"]),
        .testTarget(name: "WalkAwayCoreTests", dependencies: ["WalkAwayCore"]),
    ]
)
