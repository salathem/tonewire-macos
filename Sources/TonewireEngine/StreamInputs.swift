// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// Brings the streams of a receiver to the inputs of the card.
///
/// Every timeline of the receiver has a buffer of its own. So all streams that lie on it stay together to the
/// frame, and whatever happens on another one does not matter to them. Only a stream with a delay of its own
/// goes through a buffer of its own besides.
public final class StreamInputs: BlockSink {
    /// Where a stream lies.
    struct Lane: Equatable {
        /// The first input. The first one of the card is 0.
        var first: Int
        var channels: Int
        /// In milliseconds. `nil`: like all others.
        var delay: Int?
        /// Of the receiver.
        var timeline = 0
    }

    private enum State {
        case empty
        case lying(Lane)
        /// It fades out. Until that is over, nothing else may lie there.
        case leaving(Lane, since: Int64)
    }

    /// Who fills an input: nobody, the buffer of a timeline, or the one of a slot alone.
    private enum Owner {
        static let nobody = 0
        static func timeline(_ timeline: Int) -> Int { 1 + timeline }
        static func alone(_ slot: Int) -> Int { 101 + slot }
    }

    /// A fade takes 5 ms. The card asks for it in blocks, so that it takes a little longer.
    private static let leavesFor = 50 * FrameTime.millisecond

    let rate = Double(FrameTime.rate)
    /// Of the card.
    let channels: Int
    /// By timeline, and by slot. Each of them is only made when somebody needs it, because it has to have
    /// room for half a second.
    private let shared = InlineArray<8, AtomicLazyReference<NetworkToCard>> { _ in AtomicLazyReference() }
    private let alone = InlineArray<8, AtomicLazyReference<NetworkToCard>> { _ in AtomicLazyReference() }

    // For the threads of the network and of the card.
    /// By slot: which inputs those with a buffer of their own fill. The first input times 256, plus how many.
    /// 0: none.
    private let places = InlineArray<8, Atomic<Int>> { _ in Atomic(0) }
    /// By slot.
    private let timelines = InlineArray<8, Atomic<Int>> { _ in Atomic(0) }
    /// By input, see `Owner`.
    private let owners = InlineArray<64, Atomic<Int>> { _ in Atomic(0) }

    // Data races: only the thread that arranges them uses these.
    private nonisolated(unsafe) var states = Array(repeating: State.empty, count: Receiver.slots)
    private nonisolated(unsafe) var delay = Int64(SoundDelay.usual) * FrameTime.millisecond
    /// Of these the memory is already there: by timeline, and by slot.
    private nonisolated(unsafe) var prepared: Set<[Int]> = []

    init(channels: Int) { self.channels = channels }

    private static let longestDelay = Int64(SoundDelay.receiving.upperBound) * FrameTime.millisecond

    /// The buffer of this timeline. Not for real-time threads, except if it is certain that it is already
    /// there.
    func shared(_ timeline: Int) -> NetworkToCard {
        if let one = shared[timeline].load() { return one }
        // These numbers always work.
        let new = NetworkToCard(rate: rate, channels: channels, longestDelay: Self.longestDelay)!
        new.isMinimumExact = true
        new.minimumDelay = delay
        return shared[timeline].storeIfNil(new)
    }

    /// The same for the one of this slot alone.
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
        self.delay = Int64(delay) * FrameTime.millisecond
        for timeline in 0..<Receiver.slots {
            if let one = shared[timeline].load(), one.minimumDelay != self.delay {
                one.minimumDelay = self.delay
            }
        }
    }

    /// By slot, on which timeline they lie. Say it before the receiver gets to know it.
    func use(_ new: [Int: Int]) {
        for (slot, timeline) in new {
            // Before it plays for the first time. So no real-time thread has to wait for memory.
            if prepared.insert([timeline, slot]).inserted { shared(timeline).prepare(slot: slot) }
            timelines[slot].store(timeline, ordering: .releasing)
        }
    }

    /// By slot, `nil`: nothing lies there. Only what has changed is touched. `false`: something still has to
    /// fade out, so ask again in a moment.
    func arrange(_ lanes: [Lane?], at now: Int64) -> Bool {
        var isDone = true
        for (slot, wish) in lanes.enumerated() {
            if case .lying(let lane) = states[slot], lane != wish, !adjust(lane, to: wish, slot) {
                connect(lane, slot, isOn: false)
                states[slot] = .leaving(lane, since: now)
            }
            if case .leaving(let lane, let since) = states[slot] {
                guard now - since >= Self.leavesFor else {
                    isDone = false
                    continue
                }
                places[slot].store(0, ordering: .releasing)
                own(lane, by: Owner.nobody)
                states[slot] = .empty
            }
        }
        // Only now, because another one may want the same inputs.
        for (slot, wish) in lanes.enumerated() {
            guard case .empty = states[slot], let wish else { continue }
            guard !isTaken(wish, slot) else {
                isDone = false
                continue
            }
            if let delay = wish.delay {
                alone(slot).minimumDelay = Int64(delay) * FrameTime.millisecond
                places[slot].store(wish.first << 8 | wish.channels, ordering: .releasing)
            }
            connect(wish, slot, isOn: true)
            own(wish, by: wish.delay == nil ? Owner.timeline(wish.timeline) : Owner.alone(slot))
            states[slot] = .lying(wish)
        }
        return isDone
    }

    /// Something else still fades out there.
    private func isTaken(_ lane: Lane, _ slot: Int) -> Bool {
        (lane.first..<lane.first + lane.channels).contains {
            owners[$0].load(ordering: .relaxed) != Owner.nobody
        }
    }

    private func own(_ lane: Lane, by owner: Int) {
        for input in lane.first..<lane.first + lane.channels {
            owners[input].store(owner, ordering: .releasing)
        }
    }

    /// Only the number of its own delay is another one. Then it need not go away for that.
    private func adjust(_ lane: Lane, to wish: Lane?, _ slot: Int) -> Bool {
        guard let wish, let delay = wish.delay, lane.delay != nil else { return false }
        var same = lane
        same.delay = delay
        guard same == wish else { return false }
        alone(slot).minimumDelay = Int64(delay) * FrameTime.millisecond
        states[slot] = .lying(wish)
        return true
    }

    private func connect(_ lane: Lane, _ slot: Int, isOn: Bool) {
        for channel in 0..<lane.channels {
            let source = isOn ? NetworkChannel(slot: slot, channel: channel) : nil
            if lane.delay == nil { shared(lane.timeline).connect(source, to: lane.first + channel) } else {
                alone(slot).connect(source, to: channel)
            }
        }
    }

    /// See `NetworkToCard.startOver`.
    func startOver() {
        for i in 0..<Receiver.slots {
            shared[i].load()?.startOver()
            alone[i].load()?.startOver()
        }
    }

    /// Which channel of the network lies on this input, the first one is 0. For tests.
    func source(of input: Int) -> NetworkChannel? {
        let owner = owners[input].load(ordering: .relaxed)
        guard owner != Owner.nobody else { return nil }
        guard owner >= Owner.alone(0) else { return shared(owner - Owner.timeline(0)).source(of: input) }
        let slot = owner - Owner.alone(0)
        return alone(slot).source(of: input - places[slot].load(ordering: .relaxed) >> 8)
    }

    // MARK: - From any thread

    private func buffer(_ slot: Int) -> NetworkToCard? {
        places[slot].load(ordering: .relaxed) != 0
            ? alone[slot].load() : shared[timelines[slot].load(ordering: .relaxed)].load()
    }

    /// How late the stream in this slot is, in nanoseconds. `nil`: nothing is running.
    func delay(of slot: Int) -> Int64? { buffer(slot)?.status.delay }

    /// How much was left at least since somebody last asked, in nanoseconds. `nil`: nothing has been playing.
    /// And how many packets came after the card would have needed them. By slot.
    func takeTroubles() -> [(leastReserve: Int64?, late: Int)] {
        let together = (0..<Receiver.slots).map { timeline in
            (shared[timeline].load()?.takeLeastReserve(), shared[timeline].load()?.takeLate() ?? 0)
        }
        return (0..<Receiver.slots).map { slot in
            guard places[slot].load(ordering: .relaxed) != 0 else {
                return together[timelines[slot].load(ordering: .relaxed)]
            }
            return (alone[slot].load()?.takeLeastReserve(), alone[slot].load()?.takeLate() ?? 0)
        }
    }

    func takePeak(of channel: NetworkChannel) -> Float {
        shared[timelines[channel.slot].load(ordering: .relaxed)].load()?.takePeak(of: channel) ?? 0
    }

    // MARK: - Real-time threads
    // No lock, no waiting, and no memory is allocated.

    public func take(_ block: borrowing SoundBlock) {
        shared[block.timeline].load()?.take(block)
        for slot in 0..<Receiver.slots
        where places[slot].load(ordering: .acquiring) != 0 && block.contains(slot) {
            alone[slot].load()?.take(block)
        }
    }

    /// Like `NetworkToCard.render`.
    func render(
        frames: Int, at time: Int64,
        into room: (_ channel: Int) -> (samples: UnsafeMutablePointer<Float>, stride: Int)?
    ) {
        // Everybody has to see the same, even if somebody arranges them anew right now.
        var owner = InlineArray<64, Int>(repeating: Owner.nobody)
        var isUsed = InlineArray<8, Bool>(repeating: false)
        // One bit per input. Every one of them is filled exactly once.
        var filled: UInt64 = 0
        for input in 0..<min(channels, owner.count) {
            owner[input] = owners[input].load(ordering: .acquiring)
            if (1...Receiver.slots).contains(owner[input]) { isUsed[owner[input] - 1] = true }
        }
        for timeline in 0..<Receiver.slots where isUsed[timeline] {
            shared[timeline].load()?.render(frames: frames, at: time) { input in
                guard owner[input] == Owner.timeline(timeline) else { return nil }
                filled |= 1 << UInt64(input)
                return room(input)
            }
        }
        for slot in 0..<Receiver.slots {
            let place = places[slot].load(ordering: .acquiring)
            guard place != 0, let one = alone[slot].load() else { continue }
            let (first, count) = (place >> 8, place & 0xFF)
            one.render(frames: frames, at: time) { channel in
                let input = first + channel
                guard channel < count, input < channels, owner[input] == Owner.alone(slot) else { return nil }
                filled |= 1 << UInt64(input)
                return room(input)
            }
        }
        for input in 0..<min(channels, owner.count) where filled & 1 << UInt64(input) == 0 {
            guard let (samples, stride) = room(input) else { continue }
            for frame in 0..<frames { samples[frame * stride] = 0 }
        }
    }
}
