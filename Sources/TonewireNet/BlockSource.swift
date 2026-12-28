// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Gives the sound of a stream that is being sent, one millisecond after the other. The counterpart of
/// `BlockSink`.
///
/// **Runs on the real-time thread that also sends the packets.** So it must take no lock, wait for nothing,
/// and neither allocate nor free memory. Whatever it needs must be ready before. If it takes too long, the
/// packets of all streams go out late.
///
/// It is never called twice at the same time, not even if the sender is stopped and started again. Give every
/// stream a source of its own.
public protocol BlockSource: Sendable {
    /// Fills in the sound. What it leaves out is silent.
    ///
    /// `false`: it has nothing at the moment. Then silence goes out at once, whatever it has filled in. So
    /// whoever runs out of sound should fade out first. What comes after that begins with a fade.
    func fill(_ block: borrowing OutgoingBlock) -> Bool
}

/// One millisecond of a stream, to be filled with sound.
///
/// It is only valid during the call that brings it. That is why nobody can make a copy of it.
public struct OutgoingBlock: ~Copyable {
    /// How many samples every channel has.
    public static let frames = SendClock.frames

    /// When its first frame is recorded, on the `HostClock`. The packet goes out as soon as the last one is,
    /// so a block is asked for one millisecond after this time, or a little later. If the computer was stuck,
    /// that may be up to 100 ms later, and several are asked for shortly one after the other. So a source
    /// should keep its sound for that long.
    ///
    /// The next one usually follows without a gap. If the computer was stuck for longer, some are left out.
    public let time: Int64
    /// 1 to 8, as many as the stream has.
    public let channels: Int
    private let samples: UnsafeMutablePointer<Float>

    /// `samples` holds one channel after the other.
    init(time: Int64, channels: Int, samples: UnsafeMutablePointer<Float>) {
        self.time = time
        self.channels = channels
        self.samples = samples
    }

    /// Room for the samples of one channel, one after the other, zero at first. From -1 to 1: what is above
    /// stays at the limit, and what is not a number becomes silence. `nil`: there is no such channel.
    public func samples(of channel: Int) -> UnsafeMutableBufferPointer<Float>? {
        guard (0..<channels).contains(channel) else { return nil }
        return UnsafeMutableBufferPointer(start: samples + channel * Self.frames, count: Self.frames)
    }
}
