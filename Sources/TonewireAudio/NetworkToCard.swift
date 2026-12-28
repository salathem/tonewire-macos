// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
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
    private let late = Atomic(0)
    /// `nil`: it takes all of them.
    private let onlySlot: Int?

    /// `nil`: a rate outside of `rates`, or not 1 to 128 channels, or there is no such slot.
    ///
    /// At first every channel of the card is silent, until somebody connects it.
    ///
    /// All streams that go through the same one stay together to the frame, and all of them are equally late. If
    /// the `Receiver` has several timelines, every one of them needs its own.
    ///
    /// - Parameters:
    ///   - onlySlot: only this stream goes through. So it can have a delay of its own, and needs less memory.
    ///   - longestDelay: `minimumDelay` can be so much at most, in nanoseconds. For 500 ms it needs four times
    ///     as much memory as for 100 ms, 17 MB instead of 4 for all slots.
    public init?(
        rate: Double, channels: Int, onlySlot: Int? = nil, longestDelay: Int64 = 100 * FrameTime.millisecond
    ) {
        let count = onlySlot == nil ? NetworkChannel.count : NetworkChannel.channelsPerSlot
        guard Self.rates.contains(rate), (1...Self.channelLimit).contains(channels),
              onlySlot.map((0..<Receiver.slots).contains) != false,
              let bridge = ClockBridge(
                  from: Double(FrameTime.rate), channels: count, to: rate, longestMinimum: longestDelay)
        else { return nil }
        self.onlySlot = onlySlot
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
        guard let onlySlot, let source else { return bridge.patch.connect(source?.index, to: channel) }
        bridge.patch.connect(source.slot == onlySlot ? source.channel : nil, to: channel)
    }

    /// What this channel of the card plays.
    public func source(of channel: Int) -> NetworkChannel? {
        let source = bridge.patch.source(of: channel)
        guard let onlySlot else { return NetworkChannel(source) }
        return source == Patch.nothing ? nil : NetworkChannel(slot: onlySlot, channel: source)
    }

    /// The delay should not be shorter than this, in nanoseconds: 3 to 100 ms, 3 at first, or up to
    /// `longestDelay`. It takes more by itself if it needs more. Increase it if there are dropouts. When it
    /// changes, there is a short pause.
    public var minimumDelay: Int64 {
        get { bridge.minimumDelay }
        set { bridge.minimumDelay = newValue }
    }

    /// `true`: somebody has chosen `minimumDelay` himself, and wants exactly that, from 1 ms on. Nothing is
    /// added in advance then. It only takes more if the blocks of both sides do not leave enough time, or
    /// after sound was missing. Set it before the first block, and before `minimumDelay`.
    public var isMinimumExact: Bool {
        get { bridge.isMinimumExact }
        set { bridge.isMinimumExact = newValue }
    }

    /// The card has stopped, and will begin again with blocks of another size. Then it measures anew how much
    /// delay it needs. Otherwise it would go by the old ones.
    public func startOver() { bridge.startOver() }

    /// How much sound was left at least after a block was taken since somebody last asked, in nanoseconds. If
    /// it gets near zero, a dropout is near too. 0: there was one. `nil`: nothing has been playing.
    public func takeLeastReserve() -> Int64? { bridge.takeLeastReserve() }

    /// So many blocks of one millisecond have come since somebody last asked after the card would have needed them.
    public func takeLate() -> Int { late.exchange(0, ordering: .relaxed) }

    /// Tells the system that this slot will soon be used for the first time. Not for real-time threads.
    public func prepare(slot: Int) {
        guard onlySlot.map({ $0 == slot }) ?? (0..<Receiver.slots).contains(slot) else { return }
        let first = onlySlot == nil ? slot * NetworkChannel.channelsPerSlot : 0
        for channel in first..<first + NetworkChannel.channelsPerSlot { bridge.ring.prepare(channel) }
    }

    public var status: BufferStatus { bridge.status(at: HostClock.now) }

    /// The highest level of this channel since somebody last asked. It is measured as the sound arrives, so there is
    /// one even if no card is running. 1 is full level.
    public func takePeak(of channel: NetworkChannel) -> Float { peaks.take(channel) }

    // MARK: - The thread of the network

    public func take(_ block: borrowing SoundBlock) { take(block, now: HostClock.now) }

    func take(_ block: borrowing SoundBlock, now: Int64) {
        if let onlySlot, !block.contains(onlySlot) { return }
        guard bridge.ring.begin(frames: SoundBlock.frames, time: block.time, now: now) else { return }
        defer { bridge.ring.end() }
        if bridge.isTooLate { late.add(1, ordering: .relaxed) }
        let slots = onlySlot.map { $0..<$0 + 1 } ?? 0..<Receiver.slots
        for slot in slots {
            let audible = block.audibleChannels(in: slot)
            let isHere = block.contains(slot)
            for channel in 0..<NetworkChannel.channelsPerSlot {
                let index = slot * NetworkChannel.channelsPerSlot + channel
                let place = (slot - slots.lowerBound) * NetworkChannel.channelsPerSlot + channel
                if channel < audible, let sound = block.sound(in: slot, channel: channel) {
                    peaks.note(bridge.ring.write(place, from: sound, stride: 1), in: index)
                } else if isHere {
                    // The receiver has already faded it out.
                    bridge.ring.writeSilence(place)
                } else {
                    bridge.ring.leaveOut(place)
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
