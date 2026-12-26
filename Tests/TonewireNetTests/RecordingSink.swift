// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Takes the sound like a sound card would, and writes down what it gets. All its memory is there from the
/// beginning, because it runs on the real-time thread.
final class RecordingSink: BlockSink, @unchecked Sendable {
    struct Entry {
        /// When its first frame was recorded, and when the sink got it.
        let time, taken: Int64
        /// How many channels of slot 0 to 7 had sound in them.
        let channels: SIMD8<UInt8>
    }

    private static let capacity = 60_000
    private let entries = UnsafeMutablePointer<Entry>.allocate(capacity: capacity)
    /// The first channel of slot 0. Silence is zeros.
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: capacity * SoundBlock.frames)
    private let filled = Atomic(0)
    private let isInside = Atomic(false)
    /// Which thread brings the blocks, for the `AllocationCounter`. 0: none has come yet.
    let thread = Atomic<UInt>(0)
    /// How often it was called while it was still busy with another call.
    let overlaps = Atomic(0)
    private let holds = Atomic(false)
    private let isHolding = Atomic(false)

    deinit {
        entries.deallocate()
        samples.deallocate()
    }

    func take(_ block: borrowing SoundBlock) {
        if isInside.exchange(true, ordering: .acquiringAndReleasing) { overlaps.add(1, ordering: .relaxed) }
        thread.store(AllocationCounter.currentThread, ordering: .relaxed)
        while holds.load(ordering: .relaxed) {
            isHolding.store(true, ordering: .relaxed)
            usleep(500)
        }
        isHolding.store(false, ordering: .relaxed)
        let i = filled.load(ordering: .relaxed)
        if i < Self.capacity {
            var channels = SIMD8<UInt8>()
            for slot in 0..<8 { channels[slot] = UInt8(block.audibleChannels(in: slot)) }
            (entries + i).initialize(to: Entry(time: block.time, taken: HostClock.now, channels: channels))
            let row = samples + i * SoundBlock.frames
            if let sound = block.sound(in: 0, channel: 0) {
                row.update(from: sound, count: SoundBlock.frames)
            } else {
                row.update(repeating: 0, count: SoundBlock.frames)
            }
            filled.store(i + 1, ordering: .releasing)
        }
        isInside.store(false, ordering: .releasing)
    }

    /// Keeps the next block, and with it the thread that brings it, until `letGo`. A real sink must never do
    /// that. `false`: no block came.
    func hold() async -> Bool {
        holds.store(true, ordering: .relaxed)
        return await until { isHolding.load(ordering: .relaxed) }
    }

    func letGo() { holds.store(false, ordering: .relaxed) }

    /// How many blocks there are so far.
    var count: Int { filled.load(ordering: .acquiring) }
    func entries(from first: Int = 0) -> [Entry] {
        Array(UnsafeBufferPointer(start: entries, count: count)[first...])
    }
    /// Of the first channel of slot 0.
    var sound: [Float] { Array(UnsafeBufferPointer(start: samples, count: count * SoundBlock.frames)) }

    /// The largest step from one sample to the next. Where the blocks have a gap between them, the sink has to
    /// fade out by itself. After it the sound must begin from silence.
    var largestStepHeard: Float {
        // More may come in the meantime.
        let count = count
        var largest: Float = 0
        var begin = 0
        for i in 0..<count {
            guard i + 1 == count || entries[i + 1].time - entries[i].time > 1_500_000 else { continue }
            let first = samples + begin * SoundBlock.frames
            let part = UnsafeBufferPointer(start: first, count: (i + 1 - begin) * SoundBlock.frames)
            largest = max(largest, abs(part[0]), largestStep(part))
            begin = i + 1
        }
        return largest
    }
}

/// A receiver on the loopback interface, and what it gives.
struct Listener {
    let receiver: StreamReceiver
    let sink = RecordingSink()

    init(
        _ streams: [WantedStream], look: @escaping Reception.Look = NetworkPlace.now,
        open: @escaping Reception.Open = Reception.openSocket
    ) {
        receiver = StreamReceiver(streams: streams) { [sink] in
            Reception(interface: Loopback.interface, streams: $0, sink: sink, look: look, open: open)
        }
    }

    func status(_ slot: Int = 0) -> ReceptionStatus? { receiver.status[slot] }
    func state(_ slot: Int = 0) -> StreamState? { status(slot)?.stream.state }
    func isPlaying(_ slot: Int = 0) -> Bool { state(slot) == .playing && status(slot)?.problem == nil }
    var joins: Int { receiver.reception?.joins.load(ordering: .relaxed) ?? 0 }
    var turns: Int { receiver.reception?.turns.load(ordering: .relaxed) ?? 0 }
}

extension WantedStream {
    /// L24, entered by hand.
    init(_ slot: Int, _ group: String, _ port: UInt16, channels: Int = 8) {
        self.init(slot: slot, group: group, port: port, expected: l24(channels))
    }
}
