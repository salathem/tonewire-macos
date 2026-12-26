// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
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

    // MARK: False packets into honest streams
    //
    // **Where the limit is.** A packet has no checksum over its sound. Whoever hits the SSRC, the payload
    // type and a timestamp that has its turn decides what is heard in these frames. Nobody can tell that from
    // a talker that suddenly becomes loud, so it is allowed, for as many frames as the packet has.
    //
    // What must never happen: that a false **header** makes quiet sound loud, for example because the 24 bits
    // are read shifted, or because one channel ends up in the other. So there are two kinds of rounds. In one
    // the sound in every false packet is as quiet as the honest one. In the other it is wrong too, and then
    // the loudest packet that could be read sets the limit.

    @Test("Section 2: false packets never make the sound louder, and it comes back", arguments: 0..<Self.rounds)
    func falsePackets(number: Int) {
        let round = Round(number)
        guard let problem = round.problem(with: round.wrong) else { return }
        Issue.record("\(problem)\nWhich packets does it need? TONEWIRE_ROUND=\(number) swift test --filter replay")
    }

    /// More rounds than usual: `TONEWIRE_ROUNDS=3000 swift test --filter falsePackets`
    private static let rounds = setting("TONEWIRE_ROUNDS") ?? 60
    private static let replayed = setting("TONEWIRE_ROUND")
    private static func setting(_ name: String) -> Int? {
        ProcessInfo.processInfo.environment[name].flatMap { Int($0) }
    }

    /// Plays one round again and leaves out whatever the problem does not need. Prints what is left.
    @Test(.enabled(if: replayed != nil)) func replay() throws {
        let round = Round(try #require(Self.replayed))
        guard round.problem(with: round.wrong) != nil else { return }
        let few = shrunk(round.wrong, tries: 300) { round.problem(with: $0) != nil }
        let talkers = round.talkers.sorted { $0.key < $1.key }.map { slot, talker in
            "honest in slot \(slot): \(talker.channels) channels, \(talker.frames) frames, \(talker.bits) bits, "
                + "sequence number \(talker.sequenceNumber), timestamp \(talker.firstTimestamp)"
        }
        let packets = few.map { packet in
            let hex = packet.bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
            return "at \(Round.before + packet.time) ms in slot \(packet.slot) from "
                + "\(IPv4.text(packet.source)): \(hex)"
        }
        let problem = round.problem(with: few) ?? "It no longer happens"
        Issue.record("\(([problem] + talkers + packets).joined(separator: "\n"))")
    }

    @Test func shrinkingKeepsWhatMatters() {
        #expect(shrunk(Array(0..<100), tries: 1000) { $0.contains(17) && $0.contains(63) } == [17, 63])
        #expect(shrunk(Array(0..<100), tries: 1000) { _ in true } == [])
        #expect(shrunk([1, 2, 3], tries: 0) { _ in true } == [1, 2, 3])
    }
}

/// Leaves out what is not needed for the problem: first large pieces, then smaller and smaller ones.
private func shrunk<T>(_ all: [T], tries: Int, stillHappens: ([T]) -> Bool) -> [T] {
    var few = all
    var length = max(1, all.count / 2)
    var left = tries
    while left > 0 {
        var start = 0
        var hasShrunk = false
        while start < few.count, left > 0 {
            var fewer = few
            fewer.removeSubrange(start..<min(start + length, few.count))
            left -= 1
            if stillHappens(fewer) { (few, hasShrunk) = (fewer, true) } else { start += length }
        }
        if hasShrunk { continue }
        if length == 1 { break }
        length /= 2
    }
    return few
}

/// Two honest streams with a quiet sine, and false packets in between. Everything follows from its number.
private struct Round {
    struct WrongPacket {
        /// In milliseconds after the attack began.
        let time: Int
        let slot: Int
        let source: UInt32
        let bytes: [UInt8]
    }

    private static let level = 0.05
    /// In milliseconds. The streams are first checked for a good second.
    static let before = 1200
    private static let attack = 1125

    private(set) var talkers: [Int: TestTalker] = [:]
    private var expected: [Int: ExpectedStream] = [:]
    private(set) var wrong: [WrongPacket] = []

    init(_ number: Int) {
        var random = SeededRandom(UInt64(number) &* 0x9E37_79B9)
        let changesSound = number % 2 == 1
        for slot in 0...1 {
            var talker = TestTalker(ssrc: slot == 0 ? 0x1234_5678 : 0x8765_4321, sound: sine(level: Self.level))
            // Every third one is L16, also with channels that look like L24.
            talker.bits = Int.random(in: 0..<3, using: &random) == 0 ? 16 : 24
            talker.channels = slot == 1 ? 2 : talker.bits == 24 ? 8 : [2, 3, 6].randomElement(using: &random)!
            talker.frames = (slot == 0 ? [48, 48, 48, 16, 96] : [48, 48, 12]).randomElement(using: &random)!
            talker.sequenceNumber = UInt16.random(in: 0...65_535, using: &random)
            // Mostly both follow the same clock.
            let hasOwnTime = slot == 0 || Int.random(in: 0..<3, using: &random) == 0
            talker.firstTimestamp = hasOwnTime
                ? UInt32.random(in: 0...UInt32.max, using: &random) : talkers[0]!.firstTimestamp
            talkers[slot] = talker
            // By hand, or announced: with the right payload type, or with a wrong one.
            if let announced = [nil, 99, 96].randomElement(using: &random)! as UInt8? {
                let stream = Announcement.Stream(
                    name: "", group: "239.69.10.1", port: 5004, channels: talker.channels, rate: 48_000,
                    format: talker.stream.format, payloadType: announced)
                expected[slot] = ExpectedStream(stream, announcedBy: talker.source)
            }
        }
        for _ in 0..<[1, 3, 10, 50, 300, 1500].randomElement(using: &random)! {
            let time = Int.random(in: 0..<Self.attack, using: &random)
            let slot = Int.random(in: 0...1, using: &random)
            let talker = talkers[slot]!
            // Mostly what has its turn now, or a neighbour of that.
            let off = Int.random(in: 0..<4, using: &random) == 0
                ? Int.random(in: -40...40, using: &random) : Int.random(in: -1...2, using: &random)
            var bytes = Self.honest(talker, max(0, (Self.before + time) * 48 / talker.frames - 1 + off))
            if changesSound { Self.changeSound(&bytes, using: &random) }
            if bytes.count >= 12, !changesSound || Bool.random(using: &random) {
                Self.changeHeader(&bytes, of: talker, using: &random)
            }
            let source = Int.random(in: 0..<4, using: &random) == 0 ? address("192.0.2.66") : talker.source
            wrong.append(WrongPacket(time: time, slot: slot, source: source, bytes: bytes))
        }
        if Int.random(in: 0..<3, using: &random) == 0 {
            // A second talker on the same address, all the time. Sometimes even with the same SSRC.
            var other = talkers[0]!
            if Int.random(in: 0..<5, using: &random) > 0 { other.ssrc = 99 }
            other.sequenceNumber = UInt16.random(in: 0...65_535, using: &random)
            other.firstTimestamp = UInt32.random(in: 0...UInt32.max, using: &random)
            other.sound = sine(from: 300, level: changesSound ? 0.9 : Self.level)
            for time in stride(from: 0, to: Self.attack, by: max(1, other.frames / 48)) {
                let bytes = Self.honest(other, time * 48 / other.frames)
                wrong.append(WrongPacket(time: time, slot: 0, source: other.source, bytes: bytes))
            }
        }
        // At the same time the order stays as it came about.
        wrong = wrong.enumerated()
            .sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
    }

    private static func honest(_ talker: TestTalker, _ number: Int) -> [UInt8] {
        talker.bytes(
            Int64(number * talker.frames), talker.sequenceNumber &+ UInt16(truncatingIfNeeded: number))
    }

    /// `nil`: all is well.
    func problem(with wrong: [WrongPacket]) -> String? {
        let recorded = talkers.flatMap { slot, talker in (0..<talker.channels).map { slot * 8 + $0 } }
        let bench = ReceiverBench(talkers, expecting: expected, record: Set(recorded))
        var arePlaying: Bool { (0...1).allSatisfy { bench.state($0) == .playing } }
        bench.run(Double(Self.before) / 1000)
        guard arePlaying else { return "Not everything plays even before the first false packet" }
        // What is cut off to 16 bits is always rounded down.
        var loudest = Float(Self.level) + 1 / 32_768
        var next = 0
        func problem(after milliseconds: Int) -> String? {
            bench.forget()
            bench.run(Double(milliseconds) / 1000)
            // Written this way, "not a number" is a problem too.
            if bench.loudest <= loudest * 1.0001 { return nil }
            return "\(bench.loudest) at \(bench.second) s, but at most \(loudest) was asked for"
        }
        for time in 0..<Self.attack {
            while next < wrong.count, wrong[next].time <= time {
                let packet = wrong[next]
                loudest = max(loudest, Self.demanded(packet.bytes, of: talkers[packet.slot]!))
                bench.deliver(packet.bytes, in: packet.slot, from: packet.source)
                next += 1
            }
            if let problem = problem(after: 1) { return problem }
        }
        if let problem = problem(after: 1500) { return problem }
        // After that the honest sound is back.
        for _ in 0..<6 {
            if let problem = problem(after: 250) { return problem }
            let isRight = recorded.allSatisfy {
                abs((bench.sound($0 % 8, slot: $0 / 8).max() ?? 0) / Float(Self.level) - 1) < 0.05
            }
            if arePlaying, isRight { return nil }
            if let problem = problem(after: 1000) { return problem }
        }
        return "The honest sound is not back after nine seconds: \(bench.status(0)), \(bench.status(1))"
    }

    /// The loudest sound a reader could find in this packet.
    private static func demanded(_ bytes: [UInt8], of talker: TestTalker) -> Float {
        let size = talker.bits / 8
        guard let packet = bytes.withUnsafeBytes({ RTPPacket($0) }),
              packet.audio.count % (size * talker.channels) == 0
        else { return 0 }
        var highest: UInt32 = 0
        for i in stride(from: packet.audio.lowerBound, to: packet.audio.upperBound, by: size) {
            let low = size == 3 ? UInt32(bytes[i + 2]) << 8 : 0
            let word = UInt32(bytes[i]) << 24 | UInt32(bytes[i + 1]) << 16 | low
            highest = max(highest, (Int32(bitPattern: word) >> 8).magnitude)
        }
        return Float(highest) / 8_388_608
    }

    private static func changeSound(_ bytes: inout [UInt8], using random: inout SeededRandom) {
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
        let frame = talker.bits / 8 * talker.channels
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
