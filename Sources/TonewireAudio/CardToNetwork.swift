// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// Brings the sound of a card that has a clock and a rate of its own to the streams of a `StreamSender`. The thread
/// of the card writes into it, and `source(for:)` gives the source for every stream.
///
/// All streams stay together to the frame: the sender asks for one after the other with the same time, and the
/// place in the sound is found only once. So all of them must belong to the same `StreamSender`.
///
/// It opens no card. If the card changes its rate, make a new one. The old one may still be called for a while,
/// nothing happens then.
public final class CardToNetwork: Sendable {
    /// What the rate of the card may be. The network always has 48 kHz.
    public static let rates = NetworkToCard.rates
    /// A card may have so many channels.
    public static let channelLimit = SoundRing.channelLimit
    /// Larger blocks are left out.
    public static let frameLimit = SoundRing.frameLimit

    /// What the thread of the sender knows about a slot.
    private struct Slot: BitwiseCopyable {
        /// The last block that somebody asked for, as the bridge counts them.
        var block = 0
        /// It stays silent for so many frames.
        var waits = 0
    }

    private struct Sending {
        var slots = InlineArray<8, Slot>(repeating: Slot())
        /// Of the last block.
        var time: Int64?
    }

    /// Of the card.
    public let rate: Double
    public let channels: Int
    /// For tests.
    let bridge: ClockBridge
    private let peaks = Peaks()
    // Data races: `sending` belongs to whoever is reading from the bridge, `levels` to whoever is writing to it.
    private nonisolated(unsafe) let sending: UnsafeMutablePointer<Sending>
    /// Of every channel of the card in this block.
    private nonisolated(unsafe) let levels: UnsafeMutablePointer<Float>

    /// `nil`: a rate outside of `rates`, or not 1 to 128 channels.
    ///
    /// At first every channel of every stream is silent, until somebody connects it.
    public init?(rate: Double, channels: Int) {
        guard Self.rates.contains(rate),
              let bridge = ClockBridge(from: rate, channels: channels, to: Double(FrameTime.rate))
        else { return nil }
        self.rate = rate
        self.channels = channels
        self.bridge = bridge
        sending = .allocate(capacity: 1)
        sending.initialize(to: Sending())
        levels = .allocate(capacity: channels)
        levels.initialize(repeating: 0, count: channels)
    }

    deinit {
        sending.deallocate()
        levels.deallocate()
    }

    // MARK: - From any thread

    /// The source for the stream in this slot, 0 to 7. `nil`: there is no such slot.
    public func source(for slot: Int) -> (any BlockSource)? {
        (0..<Receiver.slots).contains(slot) ? Source(card: self, slot: slot) : nil
    }

    private struct Source: BlockSource {
        let card: CardToNetwork
        let slot: Int
        func fill(_ block: borrowing OutgoingBlock) -> Bool { card.fill(block, slot, now: HostClock.now) }
    }

    /// From now on this channel of a stream sends this one of the card (the first one is 0). `nil`, or one that the
    /// card does not have: none. The same one may go to several. Only this channel fades out and in again.
    public func connect(_ channel: Int?, to target: NetworkChannel) {
        bridge.patch.connect(channel.flatMap { (0..<channels).contains($0) ? $0 : nil }, to: target.index)
    }

    /// Which channel of the card this one sends.
    public func source(of target: NetworkChannel) -> Int? {
        let channel = bridge.patch.source(of: target.index)
        return channel == Patch.nothing ? nil : channel
    }

    /// The delay should not be shorter than this, in nanoseconds: 3 to 100 ms, 3 at first. It takes more by itself
    /// if it needs more. Increase it if there are dropouts. When it changes, there is a short pause.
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

    public var status: BufferStatus { bridge.status(at: HostClock.now) }

    /// The highest level that the card has given for this channel of a stream since somebody last asked. It is
    /// measured as the card writes, so there is one even if nothing is being sent. 1 is full level.
    public func takePeak(of channel: NetworkChannel) -> Float { peaks.take(channel) }

    // MARK: - The thread of the card

    /// Takes the next `frames` frames of the card. The first one was recorded at `time`, on the `HostClock`. If the
    /// card does not know the time, give it 0.
    ///
    /// `sound` is asked once for every channel of the card, and says where its samples are and how far it is from
    /// one to the next. `nil`: there is none, then this channel is silent.
    ///
    /// Takes no lock, waits for nothing and allocates no memory, so call it from the real-time thread of the card.
    /// `sound` must be like that too.
    public func take(
        frames: Int, at time: Int64, from sound: (_ channel: Int) -> (samples: UnsafePointer<Float>, stride: Int)?
    ) {
        take(frames: frames, at: time, now: HostClock.now, from: sound)
    }

    func take(
        frames: Int, at time: Int64, now: Int64,
        from sound: (_ channel: Int) -> (samples: UnsafePointer<Float>, stride: Int)?
    ) {
        guard bridge.ring.begin(frames: frames, time: time, now: now) else { return }
        defer { bridge.ring.end() }
        for channel in 0..<channels {
            levels[channel] = 0
            guard let (samples, stride) = sound(channel) else { continue }
            levels[channel] = bridge.ring.write(channel, from: samples, stride: stride)
        }
        for index in 0..<NetworkChannel.count {
            let channel = bridge.patch.source(of: index)
            if channel != Patch.nothing { peaks.note(levels[channel], in: index) }
        }
    }

    // MARK: - The thread of the sender

    /// `false`: somebody else is reading right now. Then this block is silent, and the sender fades in after it.
    func fill(_ block: borrowing OutgoingBlock, _ slot: Int, now: Int64) -> Bool {
        guard bridge.beginReading() else { return false }
        defer { bridge.endReading() }
        let s = sending
        if block.time != s.pointee.time {
            s.pointee.time = block.time
            bridge.find(frames: OutgoingBlock.frames, at: block.time, now: now)
        }
        if s.pointee.slots[slot].block != bridge.block {
            // If it was not asked for the block before, the stream begins just now, and the sender fades it in. Two
            // fades at once would be steeper than one. So it stays silent until the sender is done.
            let begins = s.pointee.slots[slot].block < bridge.block - 1
            let waits = begins ? bridge.fadeFrames : max(0, s.pointee.slots[slot].waits - OutgoingBlock.frames)
            s.pointee.slots[slot] = Slot(block: bridge.block, waits: waits)
        }
        let isOpen = s.pointee.slots[slot].waits == 0
        for channel in 0..<block.channels {
            guard let room = block.samples(of: channel)?.baseAddress else { continue }
            bridge.read(
                slot * NetworkChannel.channelsPerSlot + channel, into: room, stride: 1, isOpen: isOpen)
        }
        return true
    }
}
