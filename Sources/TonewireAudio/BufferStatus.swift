// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireCore

/// What a `NetworkToCard` or a `CardToNetwork` can say about itself.
public struct BufferStatus: Equatable, Sendable {
    /// How often sound was missing while it played, since the beginning. Each time it fades out, and begins again
    /// from silence.
    public var dropouts: Int
    /// How much later the sound comes out than it went in, in nanoseconds, by the times that both sides name
    /// (SPEC section 6). `nil`: nothing is playing.
    ///
    /// For a `NetworkToCard` it counts from the recording of a frame, as if the fastest packet had needed no time. So
    /// `StreamReceiver.delay` is already in it.
    public var delay: Int64?

    public var isPlaying: Bool { delay != nil }

    public init(dropouts: Int = 0, delay: Int64? = nil) {
        self.dropouts = dropouts
        self.delay = delay
    }
}

/// One of the 64 channels between the network and the card: 8 streams with 8 channels each.
public struct NetworkChannel: Hashable, Sendable {
    public static let channelsPerSlot = Receiver.channelLimit
    static let count = Receiver.slots * channelsPerSlot

    /// The same slot as in a `WantedStream`, or the one of a stream that is sent.
    public let slot: Int
    /// The first one is 0.
    public let channel: Int

    /// `nil`: there is no such slot, or no such channel. Both go from 0 to 7.
    public init?(slot: Int, channel: Int) {
        guard (0..<Receiver.slots).contains(slot), (0..<Self.channelsPerSlot).contains(channel) else { return nil }
        self.slot = slot
        self.channel = channel
    }

    init?(_ index: Int) {
        guard (0..<Self.count).contains(index) else { return nil }
        self.init(slot: index / Self.channelsPerSlot, channel: index % Self.channelsPerSlot)
    }

    var index: Int { slot * Self.channelsPerSlot + channel }
}

/// The highest level of each of the 64 channels, since somebody last asked. One thread writes, any other asks.
struct Peaks: ~Copyable, Sendable {
    // As bit patterns: for numbers from zero on the order is the same.
    private let levels = InlineArray<64, Atomic<UInt32>> { _ in Atomic(0) }

    func note(_ level: Float, in index: Int) { levels[index].max(level.bitPattern, ordering: .relaxed) }

    func take(_ channel: NetworkChannel) -> Float {
        Float(bitPattern: levels[channel.index].exchange(0, ordering: .relaxed))
    }
}
