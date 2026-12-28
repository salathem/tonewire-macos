// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// When to try something again that did not work: soon at first, then every few seconds, for ever.
struct Retry {
    private static let pauses = [0.25, 0.5, 1, 2, 5].map { Int64($0 * Double(FrameTime.second)) }
    /// If something has changed, it may work now. But every attempt can change something itself.
    private static let afterNews = FrameTime.second

    /// Since it worked the last time.
    private(set) var failures = 0
    private var last = Int64.min
    private var next = Int64.min

    func isDue(at now: Int64) -> Bool { now >= next }

    mutating func failed(at now: Int64) {
        last = now
        next = now + Self.pauses[min(failures, Self.pauses.count - 1)]
        failures += 1
    }

    mutating func startOver() { self = Retry() }

    /// Something has changed.
    mutating func hurry() { if failures > 0 { next = min(next, last + Self.afterNews) } }
}
