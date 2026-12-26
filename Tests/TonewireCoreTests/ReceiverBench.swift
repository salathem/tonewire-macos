// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Synchronization
@testable import TonewireCore

// MARK: Sound

/// The sound of a channel at a frame, as a whole number with 24 bits.
typealias Sound = @Sendable (_ channel: Int, _ frame: Int64) -> Int32

/// Every channel is 40 Hz higher than the one before it.
func sine(from hertz: Double = 440, level: Double = 0.5) -> Sound {
    { channel, frame in
        let angle = 2 * .pi * (hertz + 40 * Double(channel)) * Double(frame) / 48_000
        return Int32((level * 8_388_607 * sin(angle)).rounded())
    }
}

/// Another number for every frame and channel, never zero. So every frame in the wrong place shows.
/// Two streams that lie on each other have the same frame at the same time, but not the same number.
func numbers(_ stream: Int = 0) -> Sound {
    { channel, frame in Int32((frame &* 16 &+ Int64(channel)) & 0x3F_FFFF) + 1 + Int32(stream) << 22 }
}

/// The frame a value of `numbers` stands for, or -1. It starts again after 2¹⁸ frames.
func frame(in value: Float, channel: Int, stream: Int = 0) -> Int64 {
    let number = Int64((value * 8_388_608).rounded()) - 1 - Int64(stream) << 22
    return number >= 0 && number & 15 == Int64(channel) ? number >> 4 : -1
}

/// The same for 16 bits. It starts again after 2¹² frames.
let numbers16: Sound = { channel, frame in Int32((frame &* 8 &+ Int64(channel)) & 0x7FFF) << 8 }

func frame16(in value: Float, channel: Int) -> Int64 {
    let number = Int64((value * 32_768).rounded())
    return number >= 0 && number & 7 == Int64(channel) ? number >> 3 : -1
}

/// Every frame is the next one after the one before it.
func isUnbroken(_ frames: [Int64], startsAgainAfter round: Int64 = 1 << 18) -> Bool {
    !frames.contains(-1) && zip(frames, frames.dropFirst()).allSatisfy { $1 == ($0 + 1) % round }
}

func largestStep(_ sound: some Collection<Float>) -> Float {
    zip(sound, sound.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

/// How large it may be in a sine that fades out within 1 ms.
func allowedStep(_ hertz: Double, level: Double) -> Float {
    Float(level * (2 * sin(.pi * hertz / 48_000) + 1.5 / 47.9) * 1.005)
}

/// How large it is in a sine that goes on undisturbed.
func undisturbedStep(_ hertz: Double, level: Double) -> Float {
    Float(level * 2 * sin(.pi * hertz / 48_000) * 1.001)
}

// MARK: - A talker

/// What a user would enter by hand.
func l24(_ channels: Int) -> ExpectedStream { ExpectedStream(format: .l24, channels: channels)! }
func l16(_ channels: Int) -> ExpectedStream { ExpectedStream(format: .l16, channels: channels)! }

/// Sends one stream, in artificial time.
struct TestTalker: Sendable {
    var channels = 8
    /// Per packet.
    var frames = 48
    var rate = 48_000.0
    var payloadType: UInt8 = 99
    /// Its address.
    var source = address("192.0.2.1")
    var ssrc: UInt32 = 0x1234_5678
    var sequenceNumber: UInt16 = 0
    /// The timestamp of frame 0.
    var firstTimestamp: UInt32 = 0
    /// Its clock is faster by this many millionths.
    var ppm = 0.0
    var sound: Sound = sine()
    /// How many milliseconds after its last frame a packet arrives. `nil`: never.
    var delay: @Sendable (_ packet: Int, _ second: Double) -> Double? = { _, _ in 0.2 }
    var isOn = true
    /// 24 or 16. With 16 only the upper two bytes go out.
    var bits = 24

    /// The next frame and packet.
    var frame: Int64 = 0
    fileprivate(set) var packet = 0

    /// What this talker really sends.
    var stream: ExpectedStream { bits == 16 ? l16(channels) : l24(channels) }

    /// When the frame was recorded, in nanoseconds.
    fileprivate func time(of frame: Int64) -> Int64 { Int64(Double(frame) / (rate * (1 + ppm / 1e6)) * 1e9) }

    func bytes(_ first: Int64, _ sequenceNumber: UInt16) -> [UInt8] {
        let timestamp = firstTimestamp &+ UInt32(truncatingIfNeeded: first)
        return [UInt8](unsafeUninitializedCapacity: 12 + bits / 8 * frames * channels) { bytes, count in
            (bytes[0], bytes[1]) = (0x80, payloadType)
            (bytes[2], bytes[3]) = (UInt8(sequenceNumber >> 8), UInt8(sequenceNumber & 0xFF))
            for i in 0..<4 {
                bytes[4 + i] = UInt8(truncatingIfNeeded: timestamp >> UInt32(24 - 8 * i))
                bytes[8 + i] = UInt8(truncatingIfNeeded: ssrc >> UInt32(24 - 8 * i))
            }
            count = 12
            for i in 0..<Int64(frames) {
                for channel in 0..<channels {
                    let value = sound(channel, first + i)
                    bytes[count] = UInt8(truncatingIfNeeded: value >> 16)
                    bytes[count + 1] = UInt8(truncatingIfNeeded: value >> 8)
                    if bits == 24 { bytes[count + 2] = UInt8(truncatingIfNeeded: value) }
                    count += bits / 8
                }
            }
        }
    }

    func with(_ change: (inout TestTalker) -> Void) -> TestTalker {
        var new = self
        change(&new)
        return new
    }
}

// MARK: - The bench

/// Several talkers, the network and a `Receiver`, in artificial time.
final class ReceiverBench {
    let receiver = Receiver()
    /// By slot. With 100 added it is a second talker on the same address.
    var talkers: [Int: TestTalker]
    let beginning = FrameTime.second
    private(set) var now = FrameTime.second
    private var underway: [(arrival: Int64, slot: Int, source: UInt32, bytes: [UInt8])] = []
    private let edge = EdgeMemory()

    struct Went {
        /// When its first frame was recorded, and when the block went out.
        let time, out: Int64
        let audible: UInt8
        var delay: Int64 { out - time }
    }
    private(set) var blocks: [Went] = []
    /// Channel 3 of slot 2 has the number 2 · 8 + 3. Only these are recorded. Silence is zeros.
    private let recorded: Set<Int>
    private var heard: [Int: [Float]] = [:]

    /// `expected`: `nil` means everywhere what the talker really sends.
    init(_ talkers: [Int: TestTalker], expecting expected: [Int: ExpectedStream] = [:], record: Set<Int> = []) {
        self.talkers = talkers
        recorded = record
        for (slot, talker) in talkers where slot < 100 {
            receiver.expect(expected[slot] ?? talker.stream, in: slot)
        }
    }

    /// A single stream in slot 0.
    convenience init(_ talker: TestTalker, expecting expected: ExpectedStream? = nil, record: Set<Int> = []) {
        self.init([0: talker], expecting: expected.map { [0: $0] } ?? [:], record: record)
    }

    var second: Double { Double(now - beginning) / 1e9 }
    func status(_ slot: Int = 0) -> StreamStatus { receiver.status(of: slot, at: now) }
    func state(_ slot: Int = 0) -> StreamState { status(slot).state }
    func forget() { (heard, blocks) = ([:], []) }
    /// What was heard in this channel. Empty if it was not recorded, or if no block went out.
    func sound(_ channel: Int, slot: Int = 0) -> [Float] { heard[slot * 8 + channel] ?? [] }
    /// Of all recorded channels.
    var loudest: Float { heard.values.map { $0.map(abs).max() ?? 0 }.max() ?? 0 }
    var blocksWithSound: Int { blocks.count { $0.audible != 0 } }

    /// How far the time between two blocks was away from 1 ms at most, in nanoseconds.
    var unsteadiness: Int64 {
        zip(blocks, blocks.dropFirst()).map { abs($1.time - $0.time - FrameTime.millisecond) }.max() ?? 0
    }

    func run(_ seconds: Double) {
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
    func deliver(_ bytes: [UInt8], in slot: Int = 0, from source: UInt32 = address("192.0.2.1")) {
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

// MARK: - Memory

/// Counts how often the running thread allocates or frees memory, with the hook of the memory system
/// (`malloc_logger`).
enum AllocationCounter {
    private typealias Hook = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    private static let thread = Atomic<UInt>(0)
    private static let count = Atomic(0)
    /// The hook is valid for the whole program, so only one may count at a time.
    private static let isTaken = Atomic(false)

    static func count(_ body: () -> Void) -> Int {
        func take() -> Bool {
            isTaken.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
        }
        while !take() { usleep(1000) }
        defer { isTaken.store(false, ordering: .releasing) }
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        let place = dlsym(everywhere, "malloc_logger")!.assumingMemoryBound(to: Hook?.self)
        let old = place.pointee
        count.store(0, ordering: .relaxed)
        thread.store(UInt(bitPattern: pthread_self()), ordering: .relaxed)
        place.pointee = { kind, _, _, _, _, _ in
            // 2: memory was allocated, 4: it was freed.
            let isOurs = UInt(bitPattern: pthread_self()) == AllocationCounter.thread.load(ordering: .relaxed)
            if kind & 6 != 0, isOurs { AllocationCounter.count.add(1, ordering: .relaxed) }
        }
        body()
        place.pointee = old
        thread.store(0, ordering: .relaxed)
        return count.load(ordering: .relaxed)
    }
}
