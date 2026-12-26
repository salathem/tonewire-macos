// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// Brings the streams of a `StreamReceiver` to a sound card that has a clock and a rate of its own. Give it to one
/// receiver as the sink, and ask it for sound from the thread of the card.
///
/// It opens no card. It knows nothing about headphones either: **it limits nothing.** Whoever plays into headphones
/// must do that after it (SPEC section 9).
///
/// If the card changes its rate, make a new one. The old one may still be called for a while, nothing happens then.
public final class NetworkToCard: BlockSink {
    /// What the rate of the card may be. The network always has 48 kHz.
    public static let rates = 44_100.0...192_000
    /// A card may have so many channels.
    public static let channelLimit = ClockBridge.outputLimit
    /// Larger blocks stay silent.
    public static let frameLimit = ClockBridge.frameLimit

    /// Of the card.
    public let rate: Double
    public let channels: Int
    /// For tests.
    let bridge: ClockBridge
    private let peaks = Peaks()

    /// `nil`: a rate outside of `rates`, or not 1 to 128 channels.
    ///
    /// At first every channel of the card is silent, until somebody connects it.
    public init?(rate: Double, channels: Int) {
        guard Self.rates.contains(rate), (1...Self.channelLimit).contains(channels),
              let bridge = ClockBridge(from: Double(FrameTime.rate), channels: NetworkChannel.count, to: rate)
        else { return nil }
        self.rate = rate
        self.channels = channels
        self.bridge = bridge
    }

    // MARK: - From any thread

    /// From now on this channel of the card (the first one is 0) plays this one from the network. `nil`: none. The
    /// same one may go to several. Only this channel fades out and in again. If the card has no such channel, nothing
    /// happens.
    public func connect(_ source: NetworkChannel?, to channel: Int) {
        guard (0..<channels).contains(channel) else { return }
        bridge.patch.connect(source?.index, to: channel)
    }

    /// What this channel of the card plays.
    public func source(of channel: Int) -> NetworkChannel? { NetworkChannel(bridge.patch.source(of: channel)) }

    /// The delay should not be shorter than this, in nanoseconds: 3 to 100 ms, 3 at first. It takes more by itself
    /// if it needs more. Increase it if there are dropouts. When it changes, there is a short pause.
    public var minimumDelay: Int64 {
        get { bridge.minimumDelay }
        set { bridge.minimumDelay = newValue }
    }

    public var status: BufferStatus { bridge.status(at: HostClock.now) }

    /// The highest level of this channel since somebody last asked. It is measured as the sound arrives, so there is
    /// one even if no card is running. 1 is full level.
    public func takePeak(of channel: NetworkChannel) -> Float { peaks.take(channel) }

    // MARK: - The thread of the network

    public func take(_ block: borrowing SoundBlock) { take(block, now: HostClock.now) }

    func take(_ block: borrowing SoundBlock, now: Int64) {
        guard bridge.ring.begin(frames: SoundBlock.frames, time: block.time, now: now) else { return }
        defer { bridge.ring.end() }
        for slot in 0..<Receiver.slots {
            let audible = block.audibleChannels(in: slot)
            for channel in 0..<NetworkChannel.channelsPerSlot {
                let index = slot * NetworkChannel.channelsPerSlot + channel
                if channel < audible, let sound = block.sound(in: slot, channel: channel) {
                    peaks.note(bridge.ring.write(index, from: sound, stride: 1), in: index)
                } else {
                    // The receiver has already faded it out.
                    bridge.ring.writeSilence(index)
                }
            }
        }
    }

    // MARK: - The thread of the card

    /// Fills the next `frames` frames of the card. The first one is heard at `time`, on the `HostClock`. If the card
    /// does not know the time, give it 0.
    ///
    /// `room` is asked once for every channel of the card, and says where its samples belong and how far it is from
    /// one to the next. All of that is always filled, with silence if there is nothing else. `nil`: the card does
    /// not want this channel now.
    ///
    /// Takes no lock, waits for nothing and allocates no memory, so call it from the real-time thread of the card.
    /// `room` must be like that too.
    public func render(
        frames: Int, at time: Int64,
        into room: (_ channel: Int) -> (samples: UnsafeMutablePointer<Float>, stride: Int)?
    ) {
        render(frames: frames, at: time, now: HostClock.now, into: room)
    }

    func render(
        frames: Int, at time: Int64, now: Int64,
        into room: (_ channel: Int) -> (samples: UnsafeMutablePointer<Float>, stride: Int)?
    ) {
        guard frames > 0 else { return }
        guard bridge.beginReading() else {
            for channel in 0..<channels {
                guard let (samples, stride) = room(channel), stride > 0 else { continue }
                for frame in 0..<frames { samples[frame * stride] = 0 }
            }
            return
        }
        defer { bridge.endReading() }
        bridge.find(frames: frames, at: time, now: now)
        for channel in 0..<channels {
            guard let (samples, stride) = room(channel) else { continue }
            bridge.read(channel, into: samples, stride: stride)
        }
    }
}
