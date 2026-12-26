// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Several talkers, the network and a `Receiver`, in artificial time.
package final class ReceiverBench {
    package let receiver = Receiver()
    /// By slot. With 100 added it is a second talker on the same address.
    package var talkers: [Int: TestTalker]
    package let beginning = FrameTime.second
    package private(set) var now = FrameTime.second
    /// Gets every block at once, as long as the receiver still has it.
    package var onBlock: ((Receiver.Block) -> Void)?
    private var underway: [(arrival: Int64, slot: Int, source: UInt32, bytes: [UInt8])] = []
    private let edge = EdgeMemory()

    package struct Went {
        /// When its first frame was recorded, and when the block went out.
        package let time, out: Int64
        package let audible: UInt8
        package var delay: Int64 { out - time }
    }
    package private(set) var blocks: [Went] = []
    /// Channel 3 of slot 2 has the number 2 · 8 + 3. Only these are recorded. Silence is zeros.
    private let recorded: Set<Int>
    private var heard: [Int: [Float]] = [:]

    /// `expected`: `nil` means everywhere what the talker really sends.
    package init(
        _ talkers: [Int: TestTalker], expecting expected: [Int: ExpectedStream] = [:], record: Set<Int> = []
    ) {
        self.talkers = talkers
        recorded = record
        for (slot, talker) in talkers where slot < 100 {
            receiver.expect(expected[slot] ?? talker.stream, in: slot)
        }
    }

    /// A single stream in slot 0.
    package convenience init(
        _ talker: TestTalker, expecting expected: ExpectedStream? = nil, record: Set<Int> = []
    ) {
        self.init([0: talker], expecting: expected.map { [0: $0] } ?? [:], record: record)
    }

    package var second: Double { Double(now - beginning) / 1e9 }
    package func status(_ slot: Int = 0) -> StreamStatus { receiver.status(of: slot, at: now) }
    package func state(_ slot: Int = 0) -> StreamState { status(slot).state }
    package func forget() { (heard, blocks) = ([:], []) }
    /// What was heard in this channel. Empty if it was not recorded, or if no block went out.
    package func sound(_ channel: Int, slot: Int = 0) -> [Float] { heard[slot * 8 + channel] ?? [] }
    /// Of all recorded channels.
    package var loudest: Float { heard.values.map { $0.map(abs).max() ?? 0 }.max() ?? 0 }
    package var blocksWithSound: Int { blocks.count { $0.audible != 0 } }

    /// How far the time between two blocks was away from 1 ms at most, in nanoseconds.
    package var unsteadiness: Int64 {
        zip(blocks, blocks.dropFirst()).map { abs($1.time - $0.time - FrameTime.millisecond) }.max() ?? 0
    }

    package func run(_ seconds: Double) {
        let end = now + Int64(seconds * 1e9)
        while true {
            // Everything that is sent until shortly after the next event is already on the wire.
            for i in talkers.keys.sorted() { send(i, until: min(end, underway.first?.arrival ?? end) + 50_000_000) }
            let deadline = receiver.deadline(at: now).map { max($0, now) } ?? .max
            now = max(now, min(underway.first?.arrival ?? .max, deadline, end))
            while let first = underway.first, first.arrival <= now {
                underway.removeFirst()
                edge.with(first.bytes) {
                    receiver.take($0, from: first.source, in: first.slot, arrival: first.arrival)
                }
            }
            while let block = receiver.nextBlock(at: now) { record(block) }
            if now >= end { return }
        }
    }

    /// Delivers a finished packet right now.
    package func deliver(_ bytes: [UInt8], in slot: Int = 0, from source: UInt32 = address("192.0.2.1")) {
        edge.with(bytes) { receiver.take($0, from: source, in: slot, arrival: now) }
    }

    private func send(_ i: Int, until time: Int64) {
        guard var talker = talkers[i] else { return }
        defer { talkers[i] = talker }
        while true {
            let done = beginning + talker.time(of: talker.frame + Int64(talker.frames))
            guard done <= time else { return }
            if talker.isOn, let delay = talker.delay(talker.packet, Double(done - beginning) / 1e9) {
                let arrival = done + Int64(delay * 1e6)
                let place = underway.lastIndex { $0.arrival <= arrival }.map { $0 + 1 } ?? 0
                let bytes = talker.bytes(talker.frame, talker.sequenceNumber)
                underway.insert((arrival, i % 100, talker.source, bytes), at: place)
            }
            talker.frame += Int64(talker.frames)
            talker.packet += 1
            talker.sequenceNumber &+= 1
        }
    }

    private func record(_ block: Receiver.Block) {
        onBlock?(block)
        blocks.append(Went(time: block.time, out: now, audible: block.audible))
        for i in recorded {
            let (slot, channel) = (i / 8, i % 8)
            let isPlaying = block.audible & 1 << UInt8(slot) != 0 && channel < receiver.channels(in: slot)
            let count = Receiver.blockFrames
            heard[i, default: []] += isPlaying
                ? Array(UnsafeBufferPointer(start: receiver.sound(in: slot, channel: channel), count: count))
                : Array(repeating: 0, count: count)
        }
    }
}
