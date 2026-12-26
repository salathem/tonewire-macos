// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Section 2 of the SPEC: a wrong format is full-scale noise in someone's ear. Case 9 in its test list.
///
/// Here a stream should be L24. Its counterpart is `L16Tests`.
@Suite struct FormatTests {
    /// L16 with 3, 6 or 12 channels is as long as L24 with 2, 4 or 8. Read that way it is loud noise,
    /// however quiet it is.
    @Test("Section 2, case 9: L16 on a stream that should be L24 stays silent", arguments: [
        (3, 48, 0.1), (3, 48, 0.5), (6, 48, 0.1), (12, 48, 0.01), (6, 6, 0.1), (12, 192, 0.1),
    ])
    func sixteenBitsOfTheSameLength(channels: Int, frames: Int, level: Double) {
        let wanted = channels * 2 / 3
        let sound = sine(level: level)
        let talker = TestTalker(channels: channels, frames: frames, sound: sound, bits: 16)
        let bench = ReceiverBench(talker, expecting: l24(wanted))
        bench.run(3)
        #expect(bench.state() == .unreadable && bench.blocksWithSound == 0)
        #expect(bench.receiver.takePeak(in: 0) == 0)
        // At first it is silent, and nobody can know. When it starts then, none of that is heard either.
        // Another one goes on: so whatever was already in the ring would come out.
        let silentFirst = ReceiverBench(
            [0: talker.with { $0.sound = { channel, frame in frame < 96_000 ? 0 : sound(channel, frame) } },
             1: TestTalker(ssrc: 2)],
            expecting: [0: l24(wanted)], record: Set(0..<wanted))
        silentFirst.run(1.9)
        #expect(silentFirst.state() == .playing)
        silentFirst.run(1)
        #expect(silentFirst.state() == .unreadable && silentFirst.loudest == 0)
        #expect(silentFirst.sound(0).count > 80_000)
    }

    /// Quiet L16, for example a hum: in one millisecond it only passes through a few values. Read as L24
    /// it would be 48 dB too loud. Also next to a loud channel before or after it, and in short packets.
    @Test(arguments: [(50.0, 0.0018), (50, 0.0025), (80, 0.0018), (200, 0.0006)],
          [(-1, 48), (0, 48), (2, 48), (0, 6)])
    func quietSixteenBits(hum: (hertz: Double, level: Double), next: (loud: Int, frames: Int)) {
        let quiet = sine(from: hum.hertz - 40, level: hum.level)
        let loud = sine(from: 700, level: 0.3)
        let sound: Sound = { channel, frame in
            channel == 1 ? quiet(1, frame) : channel == next.loud ? loud(channel, frame) : 0
        }
        let bench = ReceiverBench(
            TestTalker(channels: 3, frames: next.frames, sound: sound, bits: 16), expecting: l24(2))
        bench.run(4)
        #expect(bench.state() == .unreadable && bench.blocksWithSound == 0)
        #expect(bench.receiver.takePeak(in: 0) == 0)
    }

    /// A long silence, before it perhaps a breath, and then a hum that slowly becomes louder: neither the
    /// breath nor the quiet start opens L16.
    @Test(arguments: ["noise", "hum", "nothing"]) func aBreathOpensNothing(breath: String) {
        let hum = sine(from: 10, level: 0.003)
        let quieter = sine(from: 10, level: 0.0004)
        let sound: Sound = { channel, frame in
            guard channel == 1 else { return 0 }
            if (72_000..<72_720).contains(frame) {
                return breath == "noise" ? (noise(1, frame) >> 22) << 8 : breath == "hum" ? quieter(1, frame) : 0
            }
            return frame < 134_400 ? 0 : Int32(Double(hum(1, frame)) * min(1, Double(frame - 134_400) / 48_000))
        }
        let bench = ReceiverBench(
            [0: TestTalker(channels: 3, sound: sound, bits: 16), 1: TestTalker(ssrc: 2)],
            expecting: [0: l24(2)], record: [0, 1])
        bench.run(6)
        #expect(bench.loudest < 0.01 && bench.sound(1).count > 200_000, "\(bench.loudest)")
    }

    /// Two bytes instead of three: 8 channels, 48 frames. That is no length for eight channels of L24.
    @Test func sixteenBitsOfAnotherLength() {
        let bench = ReceiverBench(TestTalker(bits: 16), expecting: l24(8))
        bench.run(0.1)
        #expect(bench.state() == .unreadable && bench.blocks.isEmpty)
        bench.run(3)
        #expect(bench.state() == .unreadable && bench.blocks.isEmpty)
    }

    /// A click made of a square wave, with complete silence in between. It is there after one second, not
    /// only after fifty beats.
    @Test func aClickWithPauses() {
        let click: Sound = { _, frame in
            frame % 24_000 < 960 ? (frame / 24 % 2 == 0 ? 4_000_000 : -4_000_000) : 0
        }
        let bench = ReceiverBench(TestTalker(channels: 2, sound: click), record: [1])
        bench.run(2.5)
        bench.forget()
        bench.run(1)
        #expect(bench.state() == .playing && bench.sound(1).count { abs($0) > 0.4 } > 1800)
    }

    /// Someone switches the talker while it plays, with the same SSRC and the same timestamps.
    @Test func switchesToSixteenBitsWhilePlaying() {
        // The other one goes on. So the fade-out is heard too.
        let bench = ReceiverBench(
            [0: TestTalker(channels: 2, ssrc: 1), 1: TestTalker(ssrc: 2)], record: [0, 1])
        bench.run(1.5)
        bench.forget()
        (bench.talkers[0]!.channels, bench.talkers[0]!.bits) = (3, 16)
        bench.run(0.2)
        #expect(bench.state() == .unreadable)
        for channel in 0...1 {
            #expect(bench.sound(channel).contains { $0 != 0 })
            #expect(largestStep(bench.sound(channel)) <= allowedStep(480, level: 0.5))
        }
        // 0.1 s after the switch there is nothing any more, and it stays that way.
        bench.run(2)
        #expect(bench.state() == .unreadable)
        for channel in 0...1 { #expect(bench.sound(channel).suffix(100_000).allSatisfy { $0 == 0 }) }
        // Corrected: it plays by itself.
        (bench.talkers[0]!.channels, bench.talkers[0]!.bits) = (2, 24)
        bench.run(1.5)
        #expect(bench.state() == .playing && bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
    }

    /// First silence, then sound: it is there at once and starts softly.
    @Test("Section 9: sound after silence starts with a fade, and without delay", arguments: [6, 48])
    func soundAfterSilence(frames: Int) {
        let tone = sine()
        let talker = TestTalker(
            channels: 2, frames: frames, sound: { channel, frame in frame < 96_000 ? 0 : tone(channel, frame) })
        let bench = ReceiverBench(talker, record: [0])
        bench.run(1.9)
        bench.forget()
        bench.run(0.2)
        let heard = bench.sound(0)
        let first = heard.firstIndex { $0 != 0 } ?? 0
        // It starts 0.1 s later, is heard 2 ms after that at most, and is fully there after 7 ms.
        #expect(abs(first - 4800) < 150, "\(first)")
        #expect(largestStep(heard) <= allowedStep(440, level: 0.5))
        #expect(heard.dropFirst(first + 336).prefix(480).max()! > 0.499)
    }

    /// A false alarm makes real sound silent. That must never happen, however wildly it jumps.
    @Test func realSoundStaysAudible() {
        for (name, sound) in Self.wildSounds {
            for frames in [6, 48] {
                let bench = ReceiverBench(TestTalker(channels: 2, frames: frames, sound: sound), record: [1])
                bench.run(2.6)
                let isHeard = bench.sound(1).suffix(4800).contains { $0 != 0 }
                #expect(bench.state() == .playing && bench.blocks.count > 1500 && isHeard,
                        "\(name), \(frames) frames: \(bench.state()), \(bench.blocks.count) blocks")
            }
        }
    }

    private static let wildSounds: [(String, Sound)] = {
        var all: [(String, Sound)] = [
            ("noise", noise),
            ("the last bit", { noise($0, $1) >> 23 }),
            ("the lower bits", { noise($0, $1) >> 14 }),
            ("from 16 bits", { noise($0, $1) & ~0xFF }),
            ("from 16 bits in the second", { $0 == 1 ? noise($0, $1) & ~0xFF : 0 }),
            ("from 8 bits in the second", { $0 == 1 ? noise($0, $1) & ~0xFFFF : 0 }),
            ("a constant in the second", { channel, _ in channel == 1 ? 4_194_304 : 0 }),
            ("noise in the second", inTheSecond { noise(1, $0) }),
            ("only top and bottom", inTheSecond { noise(1, $0) < 0 ? -8_388_608 : 8_388_607 }),
            ("square wave", inTheSecond { $0 / 24 % 2 == 0 ? 8_388_607 : -8_388_608 }),
            ("fastest square wave", inTheSecond { $0 % 2 == 0 ? 4_194_304 : -4_194_304 }),
        ]
        for factor in [2.0, 10, 1000] { all.append(("clipped \(factor) times", inTheSecond(clipped(factor)))) }
        // Left is the same as right, only 138 dB quieter and cut off: exactly its sign.
        let sines = [("sine", sine(from: 400)), ("loud sine", sine(from: 60, level: 1)),
                     ("high sine", sine(from: 9000, level: 0.9))]
        for (name, tone) in sines {
            all.append(("\(name), left only its sign", { tone(1, $1) >> ($0 == 0 ? 23 : 0) }))
            all.append(("\(name), clipped, left only its sign", { channel, frame in
                limited(tone(1, frame) &* 4) >> (channel == 0 ? 23 : 0)
            }))
        }
        // These two look like quiet L16 in every block. The first has too few different values, and in the
        // second almost all of them are at the limit.
        all.append(("half loud square wave, left only its sign", {
            ($1 / 24 % 2 == 0 ? 4_194_304 : -4_194_304) >> ($0 == 0 ? 23 : 0)
        }))
        let hum = sine(from: 260)
        all.append(("strongly clipped, left only its sign", { limited(hum(1, $1) &* 16) >> ($0 == 0 ? 23 : 0) }))
        return all
    }()
}

/// Another 24-bit word every time, but always the same for a frame and channel.
@Sendable func noise(_ channel: Int, _ frame: Int64) -> Int32 {
    var random = SeededRandom(UInt64(bitPattern: frame &* 8 &+ Int64(channel)))
    return Int32(truncatingIfNeeded: random.next() >> 40) - 8_388_608
}

func limited(_ value: Int32) -> Int32 { max(-8_388_608, min(8_388_607, value)) }

/// Only in the second channel; the first is silent except for the last bit. That is when L24 and L16 are
/// most alike.
func inTheSecond(_ sound: @escaping @Sendable (Int64) -> Int32) -> Sound {
    { channel, frame in channel == 1 ? sound(frame) : noise(channel, frame) >> 23 }
}

func clipped(_ factor: Double) -> @Sendable (Int64) -> Int32 {
    { frame in
        let value = factor * 8_388_608 * sin(2 * .pi * 997 * Double(frame) / 48_000)
        return Int32(min(max(value.rounded(), -8_388_608), 8_388_607))
    }
}
