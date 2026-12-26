// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import PackageDescription

/// Always optimized, also in debug builds. Real-time threads run this code, and without optimization
/// Swift allocates memory even for a simple loop. The tests check that it does not.
let optimized: [SwiftSetting] = [.unsafeFlags(["-O"], .when(configuration: .debug))]

let package = Package(
    name: "tonewire-macos",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TonewireCore", targets: ["TonewireCore"]),
    ],
    targets: [
        // Only calculates: packets, announcements, clocks. No sockets, no audio, no Apple frameworks,
        // so that it can be tested anywhere.
        .target(name: "TonewireCore", swiftSettings: optimized),
        .testTarget(name: "TonewireCoreTests", dependencies: ["TonewireCore"], swiftSettings: optimized),
    ]
)
