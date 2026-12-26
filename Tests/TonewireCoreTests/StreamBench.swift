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
let numbers: Sound = { channel, frame in Int32((frame &* 16 &+ Int64(channel)) & 0x3F_FFFF) + 1 }

/// The frame a value of `numbers` stands for, or -1. It starts again after 2¹⁸ frames.
func frame(in value: Float, channel: Int) -> Int64 {
    let number = Int64((value * 8_388_608).rounded()) - 1
    return number >= 0 && number & 15 == Int64(channel) ? number >> 4 : -1
}

/// Every frame is the next one after the one before it.
func isUnbroken(_ frames: [Int64]) -> Bool {
    !frames.contains(-1) && zip(frames, frames.dropFirst()).allSatisfy { $1 == ($0 + 1) & 0x3_FFFF }
}

func largestStep(_ sound: some Collection<Float>) -> Float {
    zip(sound, sound.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

/// How large it may be in a sine that fades out within 1 ms.
func allowedStep(_ hertz: Double, level: Double) -> Float {
    Float(level * (2 * sin(.pi * hertz / 48_000) + 1.5 / 47.9) * 1.005)
}

// MARK: - A talker

/// Sends one stream, in artificial time.
struct TestTalker: Sendable {
    var channels = 8
    /// Per packet.
    var frames = 48
    var rate = 48_000.0
    var payloadType: UInt8 = 99
    var ssrc: UInt32 = 0x1234_5678
    var sequenceNumber: UInt16 = 0
    /// The timestamp of frame 0.
    var firstTimestamp: UInt32 = 0
    var sound: Sound = sine()
    /// How many milliseconds after its last frame a packet arrives. `nil`: never.
    var delay: @Sendable (_ packet: Int, _ second: Double) -> Double? = { _, _ in 0.2 }
    var isOn = true
    /// 24 or 16. With 16 only the upper two bytes go out.
    var bits = 24

    /// The next frame and packet.
    var frame: Int64 = 0
    fileprivate(set) var packet = 0

    /// When the frame was recorded, in nanoseconds.
    fileprivate func time(of frame: Int64) -> Int64 { Int64(Double(frame) / rate * 1e9) }

    func bytes(_ first: Int64, _ sequenceNumber: UInt16) -> [UInt8] {
        let timestamp = firstTimestamp &+ UInt32(truncatingIfNeeded: first)
        var bytes: [UInt8] = [0x80, payloadType, UInt8(sequenceNumber >> 8), UInt8(sequenceNumber & 0xFF)]
        bytes.reserveCapacity(12 + bits / 8 * frames * channels)
        for number in [timestamp, ssrc] {
            for shift in [24, 16, 8, 0] as [UInt32] { bytes.append(UInt8(truncatingIfNeeded: number >> shift)) }
        }
        for i in 0..<Int64(frames) {
            for channel in 0..<channels {
                let value = sound(channel, first + i)
                bytes.append(UInt8(truncatingIfNeeded: value >> 16))
                bytes.append(UInt8(truncatingIfNeeded: value >> 8))
                if bits == 24 { bytes.append(UInt8(truncatingIfNeeded: value)) }
            }
        }
        return bytes
    }

    func with(_ change: (inout TestTalker) -> Void) -> TestTalker {
        var new = self
        change(&new)
        return new
    }
}

// MARK: - The bench

/// Does with one `ReceivedStream` what a receiver has to do, in artificial time.
///
/// **This is not the receiver.** The real one puts several streams on one timeline and follows the clock
/// of the talker. Here the timeline simply runs on, and every block goes out a fixed time after the
/// last packet it needs would have arrived without delay.
final class StreamBench {
    private static let tolerance = 100 * FrameTime.millisecond
    /// After this long another talker may take its place.
    private static let replacedAfter = 100 * FrameTime.millisecond

    let stream: UnsafeMutablePointer<ReceivedStream>
    /// The last block, one channel after the other.
    let block: UnsafeMutablePointer<Float>
    private(set) var now = FrameTime.second
    private let beginning = FrameTime.second
    /// When frame 0 of the timeline was recorded. `nil`: nothing has played yet.
    private var origin: Int64?
    private var position: Int64 = 0

    /// How much later than that a packet may come.
    var patience = 2 * FrameTime.millisecond
    /// They all send to the same address. The first one is the one we want to hear.
    var talkers: [TestTalker]
    private var underway: [(arrival: Int64, bytes: [UInt8])] = []
    private let edge = EdgeMemory()

    /// What came out, for these channels only. Silence is zeros.
    private(set) var heard: [Int: [Float]] = [:]
    private let recorded: [Int]
    /// How many blocks had sound in them.
    private(set) var blocksWithSound = 0

    /// `channels`: how many we expect. `nil`: as many as the first talker sends.
    init(_ talkers: TestTalker..., channels: Int? = nil, record recorded: [Int] = []) {
        self.talkers = talkers
        self.recorded = recorded
        stream = .allocate(capacity: 1)
        stream.initialize(to: ReceivedStream())
        stream.pointee.startOver(channels: channels ?? talkers[0].channels)
        let size = ReceivedStream.channelLimit * ReceivedStream.blockFrames
        block = .allocate(capacity: size)
        block.initialize(repeating: 0, count: size)
    }

    deinit {
        stream.pointee.free()
        stream.deinitialize(count: 1)
        stream.deallocate()
        block.deallocate()
    }

    var second: Double { Double(now - beginning) / 1e9 }
    var status: StreamStatus { stream.pointee.status(at: now) }
    var state: StreamState { status.state }
    func forget() { (heard, blocksWithSound) = ([:], 0) }
    /// What was heard in this channel. Empty if it was not recorded.
    func sound(_ channel: Int) -> [Float] { heard[channel] ?? [] }

    // MARK: Time

    func run(_ seconds: Double) {
        let end = now + Int64(seconds * 1e9)
        while true {
            // Everything that is sent until shortly after the next event is already on the wire.
            for i in talkers.indices { send(i, until: min(end, underway.first?.arrival ?? end) + 50_000_000) }
            now = max(now, min(underway.first?.arrival ?? .max, nextBlockTime ?? .max, end))
            while let first = underway.first, first.arrival <= now {
                underway.removeFirst()
                edge.with(first.bytes) { take($0, arrival: first.arrival) }
            }
            while let time = nextBlockTime, time <= now { record(nextBlock()) }
            if now >= end { return }
        }
    }

    /// Delivers a finished packet right now.
    func deliver(_ bytes: [UInt8]) { edge.with(bytes) { take($0, arrival: now) } }

    private func send(_ i: Int, until time: Int64) {
        while true {
            let talker = talkers[i]
            let done = beginning + talker.time(of: talker.frame + Int64(talker.frames))
            guard done <= time else { return }
            if talker.isOn, let delay = talker.delay(talker.packet, Double(done - beginning) / 1e9) {
                let new = (done + Int64(delay * 1e6), talker.bytes(talker.frame, talker.sequenceNumber))
                let place = underway.lastIndex { $0.arrival <= new.0 }.map { $0 + 1 } ?? 0
                underway.insert(new, at: place)
            }
            talkers[i].frame += Int64(talker.frames)
            talkers[i].packet += 1
            talkers[i].sequenceNumber &+= 1
        }
    }

    // MARK: What a receiver does

    /// `nil`: nothing has played yet.
    var nextBlockTime: Int64? {
        guard let origin else { return nil }
        // Packets need not start where a block starts. So the last one it needs can end this much later.
        let end = position + Int64(ReceivedStream.blockFrames + talkers[0].frames)
        return origin + FrameTime.duration(ofFrames: end) + patience
    }

    /// Writes to `block`. `false`: it is silent.
    func nextBlock() -> Bool {
        defer { position += Int64(ReceivedStream.blockFrames) }
        return stream.pointee.writeBlock(from: position, to: block)
    }

    private func record(_ hasSound: Bool) {
        if hasSound { blocksWithSound += 1 }
        for channel in recorded {
            let row = UnsafeBufferPointer(
                start: block + channel * ReceivedStream.blockFrames, count: ReceivedStream.blockFrames)
            let isPlaying = hasSound && channel < stream.pointee.channels
            heard[channel, default: []] += isPlaying ? Array(row) : Array(repeating: 0, count: row.count)
        }
    }

    func take(_ raw: UnsafeRawBufferPointer, arrival: Int64) {
        guard stream.pointee.wantedChannels > 0 else { return }
        stream.pointee.lastAnything = max(arrival, stream.pointee.lastAnything ?? .min)
        guard let packet = RTPPacket(raw) else {
            stream.pointee.unusable += 1
            return
        }
        stream.pointee.unusable = 0
        if stream.pointee.isAccepted {
            if stream.pointee.continues(packet, arrival, tolerance: Self.tolerance) {
                guard stream.pointee.keepsJumping else { return play(packet, raw, arrival) }
                stream.pointee.startOver(channels: stream.pointee.wantedChannels)
            } else {
                // Another talker, or it has started again. As long as the old one still sends, it stays.
                guard arrival - stream.pointee.lastArrival > Self.replacedAfter else { return }
                stream.pointee.isAccepted = false
                stream.pointee.missingSince = stream.pointee.lastArrival
            }
        }
        if let origin, let frames = stream.pointee.framesAsBefore(packet) {
            let frame = place(packet.timestamp)
            let here = arrival - FrameTime.duration(ofFrames: frame + Int64(frames))
            if abs(here - origin) <= patience {
                // It was only stuck in a jam.
                stream.pointee.begin(
                    at: frame, packet, frames: frames, punctual: here, position: position, format: nil, arrival)
                stream.pointee.probe = nil
                return play(packet, raw, arrival)
            }
        }
        check(packet, raw, arrival)
    }

    /// Nobody knows yet what this talker sends.
    private func check(_ packet: RTPPacket, _ raw: UnsafeRawBufferPointer, _ arrival: Int64) {
        guard let probe = stream.pointee.probe else {
            stream.pointee.probe = StreamProbe(packet, arrival)
            return
        }
        guard probe.ssrc == packet.ssrc, probe.payloadType == packet.payloadType else {
            if arrival - probe.lastArrival > Self.replacedAfter {
                stream.pointee.probe = StreamProbe(packet, arrival)
            }
            return
        }
        switch stream.pointee.probe!.take(packet, raw, arrival) {
        case .undecided:
            return
        case .unreadable:
            stream.pointee.refusal = .unreadable
        case .known(_, let rate) where rate != FrameTime.rate:
            stream.pointee.refusal = .otherRate(rate)
        case .known(let channels, _) where channels != stream.pointee.wantedChannels:
            stream.pointee.refusal = .otherChannels(channels)
        case .known:
            begin(stream.pointee.probe!, packet, arrival)
            stream.pointee.probe = nil
            return play(packet, raw, arrival)
        }
        // Maybe it still changes: go on checking.
        stream.pointee.probe = StreamProbe(packet, arrival)
    }

    private func begin(_ probe: StreamProbe, _ packet: RTPPacket, _ arrival: Int64) {
        if let origin {
            // Where it belongs on the timeline that is already running.
            let frame = FrameTime.frames(in: probe.start - origin) + probe.distance
            stream.pointee.offset = UInt32(truncatingIfNeeded: frame) &- packet.timestamp
        } else {
            // Far above zero, so that the frame before it has a valid number too.
            position = 1 << 33 | Int64(packet.timestamp)
            origin = probe.start - FrameTime.duration(ofFrames: position - probe.distance)
        }
        let frame = place(packet.timestamp)
        stream.pointee.begin(
            at: frame, packet, frames: probe.frames,
            punctual: probe.start - FrameTime.duration(ofFrames: frame - probe.distance), position: position,
            format: probe.format, arrival)
    }

    private func play(_ packet: RTPPacket, _ raw: UnsafeRawBufferPointer, _ arrival: Int64) {
        guard stream.pointee.isL24(packet, raw) else {
            // Before any of it is heard.
            stream.pointee.startOver(channels: stream.pointee.wantedChannels)
            stream.pointee.refusal = .unreadable
            return
        }
        stream.pointee.take(packet, raw, at: place(packet.timestamp), position: position, arrival)
        if let origin, let punctual = stream.pointee.punctual.value, punctual - origin > patience {
            // Everything from it comes too late, for example because a false packet put it in the wrong
            // place. A real receiver would move its timeline.
            stream.pointee.startOver(channels: stream.pointee.wantedChannels)
        }
    }

    /// The frame on the timeline that belongs to this timestamp: the closest one to the position.
    private func place(_ timestamp: UInt32) -> Int64 {
        let distance = timestamp &+ stream.pointee.offset &- UInt32(truncatingIfNeeded: position)
        return position + Int64(Int32(bitPattern: distance))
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
