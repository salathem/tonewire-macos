// swift-tools-version: 6.2
// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import PackageDescription

let package = Package(
    name: "tonewire-macos",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "TonewireCore", targets: ["TonewireCore"]),
    ],
    targets: [
        // Only calculates: packets and announcements. No sockets, no audio, no Apple frameworks,
        // so that it can be tested anywhere.
        .target(name: "TonewireCore"),
        .testTarget(name: "TonewireCoreTests", dependencies: ["TonewireCore"]),
    ]
)
