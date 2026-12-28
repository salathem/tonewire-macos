// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireAudio

/// The levels of all channels that go into the network. A `CardToNetwork` forgets a level as soon as somebody
/// has asked for it, but here two want to know: the window, and the engine.
final class LevelMeter: Sendable {
    private struct Levels {
        var shown: [Float]
        var highest: Float = 0
    }

    private let toNetwork: CardToNetwork
    private let levels: Mutex<Levels>

    init(_ toNetwork: CardToNetwork) {
        self.toNetwork = toNetwork
        levels = Mutex(Levels(shown: Array(repeating: 0, count: toNetwork.channels)))
    }

    private func read(_ levels: inout Levels) {
        for channel in levels.shown.indices {
            guard let place = NetworkChannel(card: channel) else { continue }
            let peak = toNetwork.takePeak(of: place)
            levels.shown[channel] = max(levels.shown[channel], peak)
            levels.highest = max(levels.highest, peak)
        }
    }

    /// The highest level of every channel since the window asked last. 1 is full level.
    func takeAll() -> [Float] {
        levels.withLock { levels in
            read(&levels)
            defer { levels.shown = Array(repeating: 0, count: levels.shown.count) }
            return levels.shown
        }
    }

    /// The highest of all of them since the engine asked last.
    func takeHighest() -> Float {
        levels.withLock { levels in
            read(&levels)
            defer { levels.highest = 0 }
            return levels.highest
        }
    }
}

extension NetworkChannel {
    /// Where a channel of the card goes, always: the first eight to the first stream, and so on.
    init?(card channel: Int) {
        self.init(slot: channel / Self.channelsPerSlot, channel: channel % Self.channelsPerSlot)
    }
}
