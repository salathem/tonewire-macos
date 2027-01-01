// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import PackageDescription

/// Always optimized, also in debug builds. Real-time threads run this code, and without optimization
/// Swift allocates memory even for a simple loop. The tests check that it does not.
let optimized: [SwiftSetting] = [.unsafeFlags(["-O"], .when(configuration: .debug))]

/// Pretended cards and networks, for tests and for `--demo`. A release never contains them.
let demo: [SwiftSetting] = [.define("DEMO", .when(configuration: .debug))]

let package = Package(
    name: "tonewire-macos",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TonewireCore", targets: ["TonewireCore"]),
        .library(name: "TonewireNet", targets: ["TonewireNet"]),
        .library(name: "TonewireAudio", targets: ["TonewireAudio"]),
        .library(name: "TonewireEngine", targets: ["TonewireEngine"]),
        // Alone it is only a program without texts. `App/build.sh` makes the app of it.
        .executable(name: "Tonewire", targets: ["Tonewire"]),
    ],
    targets: [
        // Only calculates: packets, announcements, clocks. No sockets, no audio, no Apple frameworks,
        // so that it can be tested anywhere.
        .target(name: "TonewireCore", swiftSettings: optimized),
        // Sockets: finds streams, receives them and sends our own. Only `SendSocket` can send anything. It
        // opens no audio device.
        .target(name: "TonewireNet", dependencies: ["TonewireCore"], swiftSettings: optimized),
        // Between the network and a sound card: a buffer in both directions that follows the clock of the
        // card. It opens no card. Whoever does calls it.
        .target(
            name: "TonewireAudio", dependencies: ["TonewireNet", "TonewireCore"], swiftSettings: optimized),
        // What the sound card shares with the app, and where it lies. The driver is built with the same file.
        .target(name: "TonewireShare", path: "Driver/Share"),
        // Sends whatever goes into the sound card "Tonewire", for ever and without anybody. The only part
        // that opens an audio device.
        .target(
            name: "TonewireEngine",
            dependencies: ["TonewireAudio", "TonewireNet", "TonewireCore", "TonewireShare"],
            swiftSettings: optimized + demo),
        // The windows and the texts, as a library, so that tests can use them too.
        .target(
            name: "TonewireApp", dependencies: ["TonewireEngine", "TonewireNet", "TonewireCore"],
            path: "App/Sources/TonewireApp",
            swiftSettings: optimized + demo + [.defaultIsolation(MainActor.self)]),
        .executableTarget(name: "Tonewire", dependencies: ["TonewireApp"], path: "App/Sources/Tonewire"),
        // Our real engine and our real driver, with an imitated Core Audio between them. App/test.sh runs it.
        // Whatever links `StandIn` calls that instead of the real Core Audio.
        .target(
            name: "StandIn", path: "App/Tests/StandIn",
            cSettings: [.headerSearchPath("../../../Driver/Tests/StandIn/include")]),
        .executableTarget(
            name: "CardTest",
            dependencies: ["TonewireEngine", "TonewireAudio", "TonewireNet", "TonewireCore", "StandIn"],
            path: "App/Tests/Card", swiftSettings: optimized + demo),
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
        .testTarget(
            name: "TonewireEngineTests",
            dependencies: [
                "TonewireEngine", "TonewireApp", "TonewireAudio", "TonewireNet", "TonewireCore",
                "TonewireTestSupport",
            ],
            swiftSettings: optimized + demo),
    ]
)
