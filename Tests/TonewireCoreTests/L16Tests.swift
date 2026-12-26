// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Streams that should be L16 (SPEC section 2). With three or six channels their packets are as long as those
/// of L24 with two or four, and L24 read as L16 is noise at full level too. So the packets must prove
/// what they are.
@Suite struct L16Tests {
    // MARK: Real L16

    @Test("Section 2, case 7: L16 with 1 to 8 channels, every channel in the right place", arguments: 1...8)
    func channelsInTheRightPlace(channels: Int) {
        let bench = ReceiverBench(
            TestTalker(channels: channels, sound: numbers16, bits: 16), record: Set(0..<channels))
        bench.run(1.5)
        #expect(bench.status() == StreamStatus(state: .playing))
        bench.forget()
        bench.run(0.5)
        let first = bench.sound(0).map { frame16(in: $0, channel: 0) }
        #expect(isUnbroken(first, startsAgainAfter: 1 << 12) && first.count > 23_000)
        for channel in 1..<8 where channel < channels {
            #expect(bench.sound(channel).map { frame16(in: $0, channel: channel) } == first, "\(channel)")
        }
        #expect(bench.receiver.channels(in: 0) == channels)
    }

    @Test(arguments: [4, 6, 12, 16, 48, 192], [2, 3]) func otherPacketLengths(length: Int, channels: Int) {
        let bench = ReceiverBench(
            TestTalker(
                channels: channels, frames: length, firstTimestamp: 980,
                sound: { numbers16($0, $1 + 1) }, bits: 16),
            record: [1])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        let heard = bench.sound(1).map { frame16(in: $0, channel: 1) }
        #expect(isUnbroken(heard, startsAgainAfter: 1 << 12) && heard.count > 23_000)
        #expect(bench.status() == StreamStatus(state: .playing))
    }

    /// Full level is the same in both formats.
    @Test func bothFormatsAreEquallyLoud() {
        let sound = sine(level: 0.999)
        let bench = ReceiverBench([
            0: TestTalker(channels: 2, ssrc: 1, sound: sound),
            1: TestTalker(channels: 2, ssrc: 2, sound: sound, bits: 16),
            2: TestTalker(channels: 3, ssrc: 3, sound: sound, bits: 16),
        ], record: [0, 8, 16])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        for slot in 1...2 {
            let pairs = zip(bench.sound(0), bench.sound(0, slot: slot))
            #expect(pairs.allSatisfy { abs($0 - $1) <= 1 / 32_768 } && bench.sound(0, slot: slot).max()! > 0.99)
        }
    }

    /// Real sound with three channels must be heard, and exactly as it is. Every one of these sounds is in
    /// one channel, and the other two are silent, as noisy as an open input, or loud too.
    @Test func realSoundIsHeard() {
        let sounds: [(String, Sound)] = [
            ("sine", sine()), ("loud sine", sine(from: 60, level: 1)), ("quiet sine", sine(level: 0.001)),
            ("very quiet hum", sine(from: 50, level: 0.0004)), ("high sine", sine(from: 3000, level: 0.9)),
            ("several sines", { sine(from: 200, level: 0.3)($0, $1) + sine(from: 1330, level: 0.2)($0, $1) }),
            ("noise", { noise($0, $1) / 10 }), ("a clipped sine", { limited(sine()($0, $1) &* 4) }),
            ("beats", { sine(level: 0.7)($0, $1) / Int32($1 % 12_000 / 100 + 1) }),
        ]
        let others: [(String, Sound)] = [
            ("silence", { _, _ in 0 }), ("open inputs", { (noise($0, $1) >> 22) << 8 }),
            ("sines", sine(level: 0.2)),
        ]
        for (name, sound) in sounds {
            for (otherName, other) in others {
                for place in 0..<3 {
                    let mix: Sound = { $0 == place ? sound($0, $1) : other($0, $1) }
                    let talker = TestTalker(channels: 3, sound: mix, bits: 16)
                    let bench = ReceiverBench(talker, record: [0, 1, 2])
                    bench.run(1.6)
                    bench.forget()
                    bench.run(0.1)
                    let title = "\(name) in channel \(place), next to \(otherName)"
                    #expect(bench.status() == StreamStatus(state: .playing), "\(title)")
                    let heard = (0..<3).map { bench.sound($0) }
                    // The receiver cannot know that the way through the network takes 0.2 ms.
                    let first = FrameTime.frames(in: bench.blocks[0].time - bench.beginning - 200_000)
                    let isExact = heard.indices.allSatisfy { channel in
                        heard[channel].indices.allSatisfy { i in
                            heard[channel][i] == Float(mix(channel, first + Int64(i)) >> 8) / 32_768
                        }
                    }
                    #expect(isExact && heard[place].contains { $0 != 0 }, "\(title)")
                }
            }
        }
    }

    /// The first of three channels is the same in L16 and L24. If the other two are completely silent,
    /// nothing can prove L16, but nothing speaks against the first one either.
    @Test func onlyTheFirstChannel() {
        let bench = ReceiverBench(
            TestTalker(channels: 6, sound: { $0 % 3 == 0 ? sine()(0, $1) : 0 }, bits: 16), record: [0, 1, 3])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        #expect(bench.state() == .playing && bench.sound(1).allSatisfy { $0 == 0 })
        for channel in [0, 3] {
            #expect(bench.sound(channel).max()! > 0.49)
            #expect(largestStep(bench.sound(channel)) <= undisturbedStep(440, level: 0.5) + 1 / 32_768)
        }
        // Now another one begins. It is heard soon, and the first one does not notice.
        bench.talkers[0]!.sound = { $0 % 3 == 0 ? sine()(0, $1) : $0 == 1 ? sine()(1, $1) : 0 }
        bench.run(0.1)
        #expect(bench.sound(1).suffix(960).max()! > 0.49)
        #expect(largestStep(bench.sound(1)) <= allowedStep(480, level: 0.5))
        #expect(largestStep(bench.sound(0)) <= undisturbedStep(440, level: 0.5) + 1 / 32_768)
    }

    /// Loud noise looks the same in both ways, so a stream that begins with it stays silent and is named.
    /// Once it has been proven, loud noise is only loud noise.
    @Test func loudNoiseProvesNothing() {
        let bench = ReceiverBench(TestTalker(channels: 3, sound: noise, bits: 16), record: [0, 1, 2])
        bench.run(3)
        #expect(bench.state() == .unreadable && bench.loudest == 0)
        bench.talkers[0]!.sound = sine()
        bench.run(1.5)
        #expect(bench.state() == .playing && bench.sound(1).suffix(480).max()! > 0.4)
        bench.talkers[0]!.sound = noise
        bench.forget()
        bench.run(2)
        #expect(bench.status() == StreamStatus(state: .playing) && bench.loudest > 0.99)
        for channel in 0..<3 { #expect(bench.sound(channel).count { abs($0) > 0.1 } > 80_000) }
    }

    @Test("Section 9: L16 after silence starts with a fade, and without delay", arguments: [2, 3])
    func soundAfterSilence(channels: Int) {
        let talker = TestTalker(
            channels: channels, sound: { $1 < 96_000 ? 0 : sine(from: 400)($0, $1) }, bits: 16)
        let bench = ReceiverBench(talker, record: [1])
        bench.run(1.9)
        #expect(bench.state() == .playing)
        bench.forget()
        bench.run(0.2)
        let first = bench.sound(1).firstIndex { $0 != 0 } ?? 0
        #expect(abs(first - 4800) < 150, "\(first)")
        #expect(bench.sound(1).dropFirst(first + 336).prefix(480).max()! > 0.499)
        // With two channels nothing needs to be proven, and the sine begins at zero by itself.
        #expect(largestStep(bench.sound(1)) <= allowedStep(440, level: 0.5))
    }

    // MARK: L24 instead

    /// Real L24 with two and four channels, in every way that could be mistaken for L16.
    private static let l24Sounds: [(String, Sound)] = [
        ("loud", sine()), ("full level", sine(level: 1)), ("quiet", sine(level: 0.001)),
        ("a hum", sine(from: 50, level: 0.0018)), ("very quiet", sine(level: 0.00002)),
        ("loud noise", noise), ("quiet noise", { noise($0, $1) / 1000 }), ("the last bit", { noise($0, $1) >> 23 }),
        ("from 16 bits", { sine()($0, $1) & ~0xFF }),
        ("quiet, from 16 bits", { sine(level: 0.001)($0, $1) & ~0xFF }),
        ("noise from 16 bits", { noise($0, $1) & ~0xFF }), ("from 8 bits", { sine()($0, $1) & ~0xFFFF }),
        ("only the second", { $0 % 2 == 1 ? sine()($0, $1) : 0 }),
        ("only the second, quiet", { $0 % 2 == 1 ? sine(from: 50, level: 0.0018)($0, $1) : 0 }),
        ("only the second, from 16 bits", { $0 % 2 == 1 ? sine()($0, $1) & ~0xFF : 0 }),
        // If it is L16, this is more than 20 times too loud, and it jumps less than in L24.
        ("quiet pulses above zero", { $0 % 2 == 1 && $1 / 24 % 2 == 0 ? 60_000 : 0 }),
        ("the same in both", { sine()(0, $1) }), ("the same in both, quiet", { sine(level: 0.0005)(0, $1) }),
        ("clipped", inTheSecond(clipped(10))),
        ("square wave", inTheSecond { $0 / 24 % 2 == 0 ? 8_388_607 : -8_388_608 }),
    ]

    /// The announcement says L16, but it is L24. It stays silent, loud or quiet.
    @Test("Section 2, case 9: L24 on a stream that should be L16 stays silent",
          arguments: [(3, 48), (6, 48), (3, 6), (6, 192)])
    func twentyFourBitsOfTheSameLength(wanted: Int, frames: Int) {
        for (name, sound) in Self.l24Sounds {
            let talker = TestTalker(channels: wanted * 2 / 3, frames: frames, ssrc: 1, sound: sound)
            // Another one goes on, so there are always blocks.
            let bench = ReceiverBench(
                [0: talker, 1: TestTalker(channels: 1, ssrc: 2)], expecting: [0: l16(wanted)],
                record: Set(0..<wanted))
            bench.run(4)
            let heard = (0..<wanted).filter { bench.sound($0).contains { $0 != 0 } }
            #expect(heard.isEmpty && bench.sound(0).count > 100_000, "\(name): channels \(heard), \(bench.loudest)")
            #expect(bench.receiver.takePeak(in: 0) == 0, "\(name)")
        }
    }

    /// If it is loud enough to hurt, it is also named.
    @Test func twentyFourBitsAreNamed() {
        for (name, sound) in Self.l24Sounds where !["the last bit", "very quiet"].contains(name) {
            let bench = ReceiverBench(TestTalker(channels: 2, sound: sound), expecting: l16(3))
            bench.run(3)
            #expect(bench.state() == .unreadable, "\(name)")
        }
    }

    /// Without any sound nobody can know. When it begins then, none of it is heard either.
    @Test("Section 2, case 9: silence proves nothing", arguments: [48, 6])
    func silenceThenTwentyFourBits(frames: Int) {
        for (name, sound) in Self.l24Sounds {
            let talker = TestTalker(
                channels: 2, frames: frames, ssrc: 1, sound: { $1 < 96_000 ? 0 : sound($0, $1) })
            let bench = ReceiverBench(
                [0: talker, 1: TestTalker(channels: 1, ssrc: 2)], expecting: [0: l16(3)], record: [0, 1, 2])
            bench.run(1.9)
            #expect(bench.state() == .playing && bench.loudest == 0)
            bench.run(2)
            #expect(bench.loudest == 0 && bench.sound(1).count > 100_000, "\(name): \(bench.loudest)")
        }
    }

    /// The first channel alone, from a source with 16 bits: byte for byte this is L16 with three channels, so
    /// it is heard, and rightly so. When the second channel begins, it is not.
    @Test func whatCannotBeToldApart() {
        let sound: Sound = { channel, frame in
            channel == 0 ? sine()(0, frame) & ~0xFF : frame < 96_000 ? 0 : sine(level: 0.01)(1, frame) & ~0xFF
        }
        let bench = ReceiverBench(
            [0: TestTalker(channels: 2, ssrc: 1, sound: sound), 1: TestTalker(ssrc: 2)],
            expecting: [0: l16(3)], record: [0, 1, 2])
        bench.run(1.9)
        #expect(bench.state() == .playing && abs(bench.sound(0).max()! - 0.5) < 0.001)
        bench.run(2)
        #expect(bench.state() == .unreadable && bench.sound(0).suffix(4800).allSatisfy { $0 == 0 })
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect((1...2).allSatisfy { bench.sound($0).allSatisfy { $0 == 0 } })
    }

    /// Someone switches the talker while it plays, with the same SSRC and the same timestamps. What came
    /// before fades out, and nothing of the noise is heard.
    @Test(arguments: [("from 24 bits", 0), ("from 16 bits", 0xFF)], [48, 64, 192])
    func switchesToTwentyFourBitsWhilePlaying(_ source: (name: String, missing: Int32), frames: Int) {
        let bench = ReceiverBench(
            [0: TestTalker(channels: 3, frames: frames, ssrc: 1, bits: 16), 1: TestTalker(ssrc: 2)],
            record: [0, 1, 2])
        bench.run(1.5)
        bench.forget()
        (bench.talkers[0]!.channels, bench.talkers[0]!.bits) = (2, 24)
        bench.talkers[0]!.sound = { sine()($0, $1) & ~source.missing }
        bench.run(0.2)
        #expect(bench.state() == .unreadable)
        for channel in 0..<3 {
            #expect(bench.sound(channel).contains { $0 != 0 })
            #expect(largestStep(bench.sound(channel)) <= allowedStep(520, level: 0.5))
        }
        bench.run(2)
        #expect(bench.state() == .unreadable)
        for channel in 0..<3 { #expect(bench.sound(channel).suffix(100_000).allSatisfy { $0 == 0 }) }
        // Corrected: it plays by itself.
        (bench.talkers[0]!.channels, bench.talkers[0]!.bits) = (3, 16)
        bench.run(1.5)
        #expect(bench.state() == .playing && bench.sound(1).suffix(480).contains { abs($0) > 0.4 })
    }

    /// The packet that is wrong is stopped itself, not only the next one, wherever the block before it ended.
    @Test(arguments: [48, 64, 100, 192]) func theFirstWrongPacketIsStopped(frames: Int) {
        for before in 1...4 {
            var check = FormatCheck(.l16)
            func take(_ channels: Int, _ bits: Int, _ number: Int) -> Bool {
                TestTalker(channels: channels, frames: frames, bits: bits).bytes(Int64(number * frames), 0)
                    .withUnsafeBytes { check.take($0, 12..<$0.count, frames: frames, channels: 3) }
            }
            let areRight = (0..<before).allSatisfy { take(3, 16, $0) }
            let isWrongTaken = take(2, 24, before)
            #expect(areRight && check.isCleared && !isWrongTaken, "after \(before) packets")
        }
    }

    /// L24 with four channels and 16 frames is as long as L16 with two channels and 48. Only the step between
    /// the timestamps tells them apart, and that takes a second packet.
    @Test func otherFramesWithTheSameLength() {
        let bench = ReceiverBench(
            [0: TestTalker(channels: 2, ssrc: 1, bits: 16), 1: TestTalker(ssrc: 2)], record: [0, 1])
        bench.run(1.5)
        bench.forget()
        bench.talkers[0] = bench.talkers[0]!.with {
            ($0.channels, $0.frames, $0.bits, $0.sound) = (4, 16, 24, noise)
        }
        bench.run(0.002)
        bench.run(3)
        #expect(bench.state() == .unreadable)
        // The first wrong packet cannot be recognised. It lasts 1 ms, and then it fades out.
        let last = bench.sound(0).lastIndex { $0 != 0 }!
        let firstWrong = bench.sound(0).firstIndex { abs($0) > 0.51 } ?? last
        #expect(last - firstWrong <= 96, "\(last - firstWrong) frames")
    }

    /// Any sounds at all, two hundred times each way: L24 never opens L16.
    @Test func anySoundAtAll() {
        var random = SeededRandom(16)
        var opened = 0
        for round in 0..<200 {
            let sounds = (0..<2).map { _ in Self.anySound(using: &random) }
            let missing: Int32 = Bool.random(using: &random) ? 0 : 0xFF
            for bits in [24, 16] {
                var check = FormatCheck(.l16)
                let talker = TestTalker(
                    channels: bits == 24 ? 2 : 3, sound: { sounds[$0 % 2]($0, $1) & ~missing }, bits: bits)
                var isRefused = false
                for i in 0..<250 where !isRefused {
                    talker.bytes(Int64(i) * 48, 0).withUnsafeBytes {
                        isRefused = !check.take($0, 12..<300, frames: 48, channels: 3)
                    }
                    if bits == 24, check.isCleared, !isRefused {
                        Issue.record("round \(round), packet \(i)")
                        return
                    }
                }
                if bits == 16, check.isCleared { opened += 1 }
            }
        }
        // Otherwise this test would prove nothing.
        #expect(opened > 120, "\(opened)")
    }

    private static func anySound(using random: inout SeededRandom) -> Sound {
        let level = pow(10, Double.random(in: -4...0, using: &random))
        let hertz = pow(10, Double.random(in: 1.3...3.7, using: &random))
        let tone = sine(from: hertz, level: level)
        switch Int.random(in: 0..<5, using: &random) {
        case 0: return { Int32(Double(noise($0, $1)) * level) }
        case 1: return { limited(Int32(max(-1e9, min(1e9, Double(tone($0, $1)) * 8)))) }
        case 2: return { $1 % 9600 < 960 ? tone($0, $1) : 0 }
        default: return tone
        }
    }
}
