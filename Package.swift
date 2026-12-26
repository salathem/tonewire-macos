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
        .library(name: "TonewireNet", targets: ["TonewireNet"]),
        .library(name: "TonewireAudio", targets: ["TonewireAudio"]),
    ],
    targets: [
        // Only calculates: packets, announcements, clocks. No sockets, no audio, no Apple frameworks,
        // so that it can be tested anywhere.
        .target(name: "TonewireCore", swiftSettings: optimized),
        // Sockets: finds streams, receives them and sends our own. Only `SendSocket` can send anything. It opens no
        // audio device.
        .target(name: "TonewireNet", dependencies: ["TonewireCore"], swiftSettings: optimized),
        // Between the network and a sound card: a buffer in both directions that follows the clock of the card. It
        // opens no card. Whoever does calls it.
        .target(
            name: "TonewireAudio", dependencies: ["TonewireNet", "TonewireCore"], swiftSettings: optimized),
        // Talkers and sounds that all test targets use. Not part of the products.
        .target(
            name: "TonewireTestSupport", dependencies: ["TonewireCore"], path: "Tests/TonewireTestSupport",
            swiftSettings: optimized),
        .testTarget(
            name: "TonewireCoreTests", dependencies: ["TonewireCore", "TonewireTestSupport"],
            swiftSettings: optimized),
        .testTarget(
            name: "TonewireNetTests",
            dependencies: ["TonewireNet", "TonewireAudio", "TonewireCore", "TonewireTestSupport"],
            swiftSettings: optimized),
        .testTarget(
            name: "TonewireAudioTests",
            dependencies: ["TonewireAudio", "TonewireNet", "TonewireCore", "TonewireTestSupport"],
            swiftSettings: optimized),
    ]
)
