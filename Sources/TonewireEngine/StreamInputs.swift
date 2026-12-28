// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// Brings the streams of a receiver to the inputs of the card.
///
/// All of them go through one buffer, so they stay together to the frame. That matters if the channels of one
/// device come in several streams. Only a stream with a delay of its own goes through a buffer of its own.
public final class StreamInputs: BlockSink {
    /// Where a stream lies.
    struct Lane: Equatable {
        /// The first input. The first one of the card is 0.
        var first: Int
        var channels: Int
        /// In milliseconds. `nil`: like all others.
        var delay: Int?
    }

    private enum State {
        case empty
        case lying(Lane)
        /// It fades out. Until that is over, nothing else may lie there.
        case leaving(since: Int64)
    }

    /// A fade takes 5 ms. The card asks for it in blocks, so that it takes a little longer.
    private static let leavesFor = 50 * FrameTime.millisecond

    let rate = Double(FrameTime.rate)
    /// Of the card.
    let channels: Int
    let together: NetworkToCard
    /// By slot. Each of them is only made when somebody needs it, because it has to have room for half a
    /// second.
    private let alone = InlineArray<8, AtomicLazyReference<NetworkToCard>> { _ in AtomicLazyReference() }
    /// For the threads of the network and of the card, by slot: which inputs those with a buffer of their own
    /// fill. The first input times 256, plus how many. 0: none.
    private let places = InlineArray<8, Atomic<Int>> { _ in Atomic(0) }
    // Data races: only the thread that arranges them uses it.
    private nonisolated(unsafe) var states = Array(repeating: State.empty, count: Receiver.slots)

    init(channels: Int) {
        self.channels = channels
        // These numbers always work.
        together = NetworkToCard(rate: rate, channels: channels, longestDelay: Self.longestDelay)!
        together.isMinimumExact = true
    }

    private static let longestDelay = Int64(SoundDelay.receiving.upperBound) * FrameTime.millisecond

    /// The buffer of this slot alone. Not for real-time threads, except if it is certain that it is already
    /// there.
    func alone(_ slot: Int) -> NetworkToCard {
        if let one = alone[slot].load() { return one }
        let new = NetworkToCard(
            rate: rate, channels: NetworkChannel.channelsPerSlot, onlySlot: slot,
            longestDelay: Self.longestDelay)!
        new.isMinimumExact = true
        return alone[slot].storeIfNil(new)
    }

    // MARK: - From one thread

    /// So late are all streams that have no delay of their own, in milliseconds.
    func setDelay(_ delay: Int) {
        let new = Int64(delay) * FrameTime.millisecond
        if together.minimumDelay != new { together.minimumDelay = new }
    }

    /// By slot, `nil`: nothing lies there. Only what has changed is touched. `false`: something still has to
    /// fade out, so ask again in a moment.
    func arrange(_ lanes: [Lane?], at now: Int64) -> Bool {
        var isDone = true
        for (slot, wish) in lanes.enumerated() {
            if case .lying(let lane) = states[slot], lane != wish, !adjust(lane, to: wish, slot) {
                connect(lane, slot, isOn: false)
                states[slot] = .leaving(since: now)
            }
            if case .leaving(let since) = states[slot] {
                guard now - since >= Self.leavesFor else {
                    isDone = false
                    continue
                }
                places[slot].store(0, ordering: .releasing)
                states[slot] = .empty
            }
            if case .empty = states[slot], let wish {
                if let delay = wish.delay {
                    alone(slot).minimumDelay = Int64(delay) * FrameTime.millisecond
                    places[slot].store(wish.first << 8 | wish.channels, ordering: .releasing)
                }
                connect(wish, slot, isOn: true)
                states[slot] = .lying(wish)
            }
        }
        return isDone
    }

    /// Only the number of its own delay is another one. Then it need not go away for that.
    private func adjust(_ lane: Lane, to wish: Lane?, _ slot: Int) -> Bool {
        guard let wish, let delay = wish.delay, lane.delay != nil, wish.first == lane.first,
              wish.channels == lane.channels
        else { return false }
        alone(slot).minimumDelay = Int64(delay) * FrameTime.millisecond
        states[slot] = .lying(wish)
        return true
    }

    private func connect(_ lane: Lane, _ slot: Int, isOn: Bool) {
        for channel in 0..<lane.channels {
            let source = isOn ? NetworkChannel(slot: slot, channel: channel) : nil
            if lane.delay == nil { together.connect(source, to: lane.first + channel) } else {
                alone(slot).connect(source, to: channel)
            }
        }
    }

    /// See `NetworkToCard.startOver`.
    func startOver() {
        together.startOver()
        for slot in 0..<Receiver.slots { alone[slot].load()?.startOver() }
    }

    // MARK: - From any thread

    private func buffer(_ slot: Int) -> NetworkToCard {
        places[slot].load(ordering: .relaxed) != 0 ? alone(slot) : together
    }

    /// How late the stream in this slot is, in nanoseconds. `nil`: nothing is running.
    func delay(of slot: Int) -> Int64? { buffer(slot).status.delay }
    /// How much was left at least since somebody last asked, in nanoseconds, by slot. `nil`: nothing has been
    /// playing.
    func takeLeastReserves() -> [Int64?] {
        let shared = together.takeLeastReserve()
        return (0..<Receiver.slots).map { slot in
            places[slot].load(ordering: .relaxed) == 0 ? shared : alone(slot).takeLeastReserve()
        }
    }
    func takePeak(of channel: NetworkChannel) -> Float { together.takePeak(of: channel) }

    // MARK: - Real-time threads
    // No lock, no waiting, and no memory is allocated.

    public func take(_ block: borrowing SoundBlock) {
        together.take(block)
        for slot in 0..<Receiver.slots where places[slot].load(ordering: .acquiring) != 0 {
            alone[slot].load()?.take(block)
        }
    }

    /// Like `NetworkToCard.render`.
    func render(
        frames: Int, at time: Int64,
        into room: (_ channel: Int) -> (samples: UnsafeMutablePointer<Float>, stride: Int)?
    ) {
        together.render(frames: frames, at: time, into: room)
        for slot in 0..<Receiver.slots {
            let place = places[slot].load(ordering: .acquiring)
            guard place != 0, let one = alone[slot].load() else { continue }
            let (first, count) = (place >> 8, place & 0xFF)
            one.render(frames: frames, at: time) { channel in
                channel < count && first + channel < channels ? room(first + channel) : nil
            }
        }
    }
}
