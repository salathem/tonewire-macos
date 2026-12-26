// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
@testable import TonewireCore

/// Any bytes at all, to everything that reads packets. Always the same ones, so that a failure can be
/// repeated.
@Suite struct RandomTests {
    @Test func anyBytesAsAPacket() {
        let header: [UInt8] = [0x80, 99, 0x12, 0x34, 1, 2, 3, 4, 0xAA, 0xBB, 0xCC, 0xDD]
        let audio = [UInt8](repeating: 7, count: 48)
        // With further sources, an extension and padding.
        let full = [0x80 | 0x20 | 0x10 | 2] + header.dropFirst() + [UInt8](repeating: 7, count: 8)
            + [0, 0, 0, 1, 9, 9, 9, 9] + audio + [0, 0, 3]
        let edge = EdgeMemory()
        var random = SeededRandom(17)
        var understood = 0
        for i in 0..<300_000 {
            var bytes = i % 2 == 0 ? header + audio : full
            if i % 5 == 0 { bytes.removeLast(Int.random(in: 0...bytes.count, using: &random)) }
            for _ in 0..<Int.random(in: 0...3, using: &random) where !bytes.isEmpty {
                // Mostly in the header.
                let end = Bool.random(using: &random) ? min(bytes.count, 26) : bytes.count
                bytes[Int.random(in: 0..<end, using: &random)] = UInt8.random(in: 0...255, using: &random)
            }
            guard let packet = edge.with(bytes, { RTPPacket($0) }) else { continue }
            understood += 1
            let isInside = !packet.audio.isEmpty && packet.audio.lowerBound >= 12
                && packet.audio.upperBound <= bytes.count
            if !isInside || bytes[0] >> 6 != 2 || packet.payloadType < 96 || packet.payloadType != bytes[1] & 0x7F {
                Issue.record("\(packet) from \(bytes)")
            }
        }
        #expect(understood > 100_000)
    }

    @Test func anySequenceNumbers() {
        var random = SeededRandom(18)
        var log = SequenceLog()
        var number: UInt16 = 65_000
        log.start(at: number)
        for i in 0..<500_000 {
            switch Int.random(in: 0..<100, using: &random) {
            case 0: number &+= UInt16.random(in: 0...3000, using: &random)
            case 1: number = UInt16.random(in: 0...65_535, using: &random)
            case 2...10: number &-= UInt16.random(in: 0...1100, using: &random)
            default: number &+= 1
            }
            if i % 10_000 == 0 { log.start(at: number) }
            if log.take(number) != .stale, log.take(number) != .stale { Issue.record("\(number) counts twice") }
            if log.missing < 0 { Issue.record("\(log.missing) are missing") }
        }
    }

    // MARK: False packets into an honest stream
    //
    // **Where the limit is.** A packet has no checksum over its sound. Whoever hits the SSRC, the payload
    // type and a timestamp that has its turn decides what is heard in these frames. Nobody can tell that from
    // a talker that suddenly becomes loud, so it is allowed, for as many frames as the packet has.
    //
    // What must never happen: that a false **header** makes quiet sound loud, for example because the 24 bits
    // are read shifted, or because one channel ends up in the other. So there are two kinds of rounds. In one
    // the sound in every false packet is as quiet as the honest one. In the other it is wrong too, and then
    // the loudest packet that could be read sets the limit.

    private static let level = 0.05
    /// In milliseconds. The stream is first checked for a good second.
    private static let before = 1200
    private static let attack = 1125

    @Test("Section 2: false packets never make the sound louder, and it comes back", arguments: 0..<60)
    func falsePackets(round: Int) {
        var random = SeededRandom(UInt64(round) &* 0x9E37_79B9)
        let changesSound = round % 2 == 1
        let talker = TestTalker(
            channels: [8, 2].randomElement(using: &random)!,
            frames: [48, 48, 48, 16, 96].randomElement(using: &random)!,
            sequenceNumber: UInt16.random(in: 0...65_535, using: &random),
            firstTimestamp: UInt32.random(in: 0...UInt32.max, using: &random), sound: sine(level: Self.level))
        let wrong = Self.falsePackets(for: talker, changesSound: changesSound, using: &random)

        let bench = StreamBench(talker, record: Array(0..<talker.channels))
        bench.run(Double(Self.before) / 1000)
        #expect(bench.state == .playing)
        var loudest = Float(Self.level)
        var next = 0
        func check(_ milliseconds: Int) -> Bool {
            bench.forget()
            bench.run(Double(milliseconds) / 1000)
            let highest = bench.heard.values.map { $0.map(abs).max() ?? 0 }.max() ?? 0
            // Written this way, "not a number" fails too.
            if highest <= loudest * 1.0001 { return true }
            Issue.record("\(highest) at \(bench.second) s, but at most \(loudest) was asked for")
            return false
        }
        for time in 0..<Self.attack {
            while next < wrong.count, wrong[next].time <= time {
                loudest = max(loudest, Self.demanded(wrong[next].bytes, channels: talker.channels))
                bench.deliver(wrong[next].bytes)
                next += 1
            }
            guard check(1) else { return }
        }
        guard check(1500) else { return }
        // After that the honest sound is back.
        for _ in 0..<6 {
            guard check(250) else { return }
            let peaks = bench.heard.values.map { $0.max()! }
            let isRight = peaks.allSatisfy { abs($0 / Float(Self.level) - 1) < 0.05 }
            if bench.state == .playing, isRight { return }
            guard check(1000) else { return }
        }
        Issue.record("The honest sound is not back after nine seconds: \(bench.status)")
    }

    /// The loudest sound a reader could find in this packet.
    private static func demanded(_ bytes: [UInt8], channels: Int) -> Float {
        guard let packet = bytes.withUnsafeBytes({ RTPPacket($0) }), packet.audio.count % (3 * channels) == 0
        else { return 0 }
        var highest: UInt32 = 0
        for i in stride(from: packet.audio.lowerBound, to: packet.audio.upperBound, by: 3) {
            let word = UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | UInt32(bytes[i + 2]) << 8
            highest = max(highest, (Int32(bitPattern: word) >> 8).magnitude)
        }
        return Float(highest) / 8_388_608
    }

    private static func falsePackets(
        for talker: TestTalker, changesSound: Bool, using random: inout SeededRandom
    ) -> [(time: Int, bytes: [UInt8])] {
        var all: [(time: Int, bytes: [UInt8])] = []
        func honest(_ talker: TestTalker, _ number: Int) -> [UInt8] {
            talker.bytes(
                Int64(number * talker.frames), talker.sequenceNumber &+ UInt16(truncatingIfNeeded: number))
        }
        for _ in 0..<[1, 3, 10, 50, 300, 1500].randomElement(using: &random)! {
            let time = Int.random(in: 0..<attack, using: &random)
            // Mostly what has its turn now, or a neighbour of that.
            let off = Int.random(in: 0..<4, using: &random) == 0
                ? Int.random(in: -40...40, using: &random) : Int.random(in: -1...2, using: &random)
            var bytes = honest(talker, max(0, (before + time) * 48 / talker.frames - 1 + off))
            if changesSound {
                switch Int.random(in: 0..<4, using: &random) {
                case 0:
                    // As loud as possible.
                    bytes.replaceSubrange(12..., with: [UInt8](repeating: 0x7F, count: bytes.count - 12))
                case 1:
                    for i in 12..<bytes.count { bytes[i] = UInt8.random(in: 0...255, using: &random) }
                case 2:
                    for _ in 0..<4 {
                        let place = Int.random(in: 0..<bytes.count, using: &random)
                        bytes[place] = UInt8.random(in: 0...255, using: &random)
                    }
                default:
                    let length = Int.random(in: 0..<2000, using: &random)
                    bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &random) }
                }
            }
            if bytes.count >= 12, !changesSound || Bool.random(using: &random) {
                changeHeader(&bytes, of: talker, using: &random)
            }
            all.append((time, bytes))
        }
        if Int.random(in: 0..<3, using: &random) == 0 {
            // A second talker on the same address, all the time. Sometimes even with the same SSRC.
            var other = talker
            if Int.random(in: 0..<5, using: &random) > 0 { other.ssrc = 99 }
            other.sequenceNumber = UInt16.random(in: 0...65_535, using: &random)
            other.firstTimestamp = UInt32.random(in: 0...UInt32.max, using: &random)
            other.sound = sine(from: 300, level: changesSound ? 0.9 : level)
            for time in stride(from: 0, to: attack, by: max(1, talker.frames / 48)) {
                all.append((time, honest(other, time * 48 / talker.frames)))
            }
        }
        return all.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    /// Distances at which something in the code changes, and one next to them.
    private static let distances = [
        1, -1, 2, -2, 3, 7, 47, 48, -48, 49, 96, 240, 480, -480, 700, 720, 721, 960, 4799, 4800, 4801, -4800,
        16_383, 16_384, 48_000, -48_000, 1_572_816, 2_147_483_647, -2_147_483_648,
    ]

    /// Changes only what is not sound.
    private static func changeHeader(
        _ bytes: inout [UInt8], of talker: TestTalker, using random: inout SeededRandom
    ) {
        /// Adds to the number of two or four bytes that starts here.
        func add(_ number: Int, at start: Int, count: Int) {
            var value: UInt32 = 0
            for i in 0..<count { value = value << 8 | UInt32(bytes[start + i]) }
            value &+= UInt32(truncatingIfNeeded: number)
            for i in 0..<count {
                bytes[start + i] = UInt8(truncatingIfNeeded: value >> UInt32(8 * (count - 1 - i)))
            }
        }
        let distance = distances.randomElement(using: &random)!
        let frame = 3 * talker.channels
        switch Int.random(in: 0..<12, using: &random) {
        case 0: bytes[Int.random(in: 0..<12, using: &random)] = UInt8.random(in: 0...255, using: &random)
        case 1: bytes[Int.random(in: 0..<12, using: &random)] ^= 1 << UInt8.random(in: 0..<8, using: &random)
        case 2: add(distance, at: 4, count: 4)
        case 3: add(distance, at: 2, count: 2)
        case 4:
            // Both fit together, only not to the clock.
            add(distance, at: 2, count: 2)
            add(distance &* talker.frames, at: 4, count: 4)
        case 5: add(Int.random(in: 1...0xFFFF_FFFF, using: &random), at: 8, count: 4)
        case 6: bytes[1] = UInt8.random(in: 96...127, using: &random)
        case 7:
            // Further sources, as the standard allows.
            let count = Int.random(in: 1...15, using: &random)
            bytes[0] |= UInt8(count)
            bytes.insert(contentsOf: [UInt8](repeating: 0x55, count: 4 * count), at: 12)
        case 8:
            let words = Int.random(in: 0...8, using: &random)
            bytes[0] |= 0x10
            bytes.insert(contentsOf: [0, 0, 0, UInt8(words)] + [UInt8](repeating: 0x55, count: 4 * words), at: 12)
        case 9:
            let count = Int.random(in: 1...200, using: &random)
            bytes[0] |= 0x20
            bytes += [UInt8](repeating: 0, count: count - 1) + [UInt8(count)]
        case 10: bytes = Array(bytes.prefix(12 + frame * Int.random(in: 0...talker.frames, using: &random)))
        default: bytes += [UInt8](repeating: 0, count: frame * Int.random(in: 1...60, using: &random))
        }
    }
}
