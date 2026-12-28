// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// Everything that goes out: from the card into our own streams.
final class Sending {
    let streams: [OwnStream]
    let toNetwork: CardToNetwork
    let meter: LevelMeter
    let outlet: any StreamOutlet

    init(_ setup: Setup, lastVersion: UInt64, _ parts: Worker.Parts) {
        streams = setup.streams(lastVersion: lastVersion)
        // A setup that is not valid never comes here, and these numbers always work.
        toNetwork = CardToNetwork(rate: Double(FrameTime.rate), channels: setup.channels)!
        toNetwork.isMinimumExact = true
        for channel in 0..<setup.channels {
            toNetwork.connect(channel, to: NetworkChannel(card: channel)!)
        }
        meter = LevelMeter(toNetwork)
        outlet = parts.openOutlet(setup.interface)
        // At once, and whether there is sound or not: whoever listens at the other end should always find
        // them.
        for (slot, stream) in streams.enumerated() {
            outlet.begin(stream, from: parts.tap(toNetwork.source(for: slot)!, slot))
        }
        setDelay(setup.sendDelay)
    }

    /// In milliseconds, until the packet leaves. The sound pauses for a moment, but the stream goes on.
    func setDelay(_ delay: Int) {
        let new = Int64(delay) * FrameTime.millisecond - Self.packet
        if toNetwork.minimumDelay != new { toNetwork.minimumDelay = new }
    }

    /// A packet leaves when its last frame is there, one millisecond after the first one.
    private static let packet = FrameTime.millisecond

    /// From the moment a program plays a frame until its packet leaves, in nanoseconds. `nil`: nothing is
    /// running.
    var delay: Int64? { toNetwork.status.delay.map { $0 + Self.packet } }
}
