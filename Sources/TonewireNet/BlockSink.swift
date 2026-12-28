// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Takes the sound that is being received, one millisecond after the other.
///
/// **Runs on the real-time thread that also reads the packets.** So it must take no lock, wait for nothing,
/// and neither allocate nor free memory. Whatever it needs must be ready before. If it takes too long, the
/// packets of all streams pile up behind it.
///
/// It is never called twice at the same time, not even if the receiver is stopped and started again.
///
/// **If all streams are quiet, it is not called at all,** and the last block may end in the middle of the
/// sound. So whoever runs out of blocks must fade out by itself (SPEC section 9). What comes after a pause
/// begins with a fade.
public protocol BlockSink: Sendable {
    func take(_ block: borrowing SoundBlock)
}

/// One millisecond of everything that is being received.
///
/// It is only valid during the call that brings it. That is why nobody can make a copy of it.
public struct SoundBlock: ~Copyable {
    /// How many samples every channel has.
    public static let frames = Receiver.blockFrames

    /// When its first frame was recorded, on the `HostClock`.
    ///
    /// Without a network clock nobody can say how long the packets were underway. So this is the time as
    /// if the fastest of them had needed none.
    public let time: Int64
    /// Which timeline of the `Receiver` it belongs to, 0 to 7. Those of one timeline follow each other without a
    /// gap, but each one has blocks of its own. Whoever gives all streams the same one only gets 0.
    public let timeline: Int
    private let audible: UInt8
    private let members: UInt8
    private let receiver: Receiver

    init(_ block: Receiver.Block, of receiver: Receiver) {
        time = block.time
        timeline = block.timeline
        audible = block.audible
        members = block.members
        self.receiver = receiver
    }

    /// Whether this slot lies on its timeline. If not, the block says nothing about it.
    public func contains(_ slot: Int) -> Bool {
        (0..<Receiver.slots).contains(slot) && members & 1 << UInt8(slot) != 0
    }

    /// How many channels of this slot have sound in them. The others are silent. If there is no such slot,
    /// nothing is in it.
    public func audibleChannels(in slot: Int) -> Int {
        (0..<Receiver.slots).contains(slot) && audible & 1 << UInt8(slot) != 0 ? receiver.channels(in: slot) : 0
    }

    /// The samples of one channel, from -1 to 1, one after the other. `nil`: it is silent.
    public func sound(in slot: Int, channel: Int) -> UnsafePointer<Float>? {
        guard (0..<audibleChannels(in: slot)).contains(channel) else { return nil }
        return receiver.sound(in: slot, channel: channel)
    }
}
