// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio

/// Another channel for an output while it plays.
@Suite struct PatchTests {
    /// Channel k has (k + 1) · 25 Hz, at most 1000 Hz.
    private static func hertz(_ channel: Int) -> Double { Double(channel % 40 + 1) * 25 }

    private func bench(
        channels: Int = 128, readerRate: Double = 48_000, readerBlock: Int = 64, connect: [Int?]
    ) -> TwoClocks {
        let bench = TwoClocks(
            from: 48_000, channels: channels, to: readerRate, readerBlock: readerBlock, connect: connect)
        bench.sound = { channel, time in 0.5 * sin(2 * .pi * Self.hertz(channel) * time) }
        return bench
    }

    private func plays(_ sound: some Collection<Float>, _ hertz: Double, rate: Double = 48_000) -> Bool {
        let fit = SineFit(sound.suffix(4800), near: hertz, rate: rate)
        return fit.distance > 60 && abs(fit.level - 0.5) < 0.005
    }

    @Test func everyChannelInItsPlace() {
        let bench = bench(connect: [5, 127, nil, 0, 128, 5, -3])
        bench.run(1)
        #expect(plays(bench.heard[0], 150) && plays(bench.heard[1], 200) && plays(bench.heard[3], 25))
        #expect(bench.heard[5] == bench.heard[0])
        // Nothing, and what this device does not have.
        #expect([2, 4, 6].allSatisfy { bench.heard[$0].allSatisfy { $0 == 0 } })
    }

    /// First completely silent, then the new one: never a click, never both at once. And the output next to it does
    /// not notice.
    @Test(arguments: [16, 64, 128, 1024], [48_000.0, 96_000])
    func anotherChannel(readerBlock: Int, readerRate: Double) {
        let bench = bench(channels: 32, readerRate: readerRate, readerBlock: readerBlock, connect: [3, 7])
        bench.run(1)
        let fade = Int(0.005 * readerRate)
        let first = bench.heard[0].count
        bench.connect([20, 7])
        bench.run(0.3)
        let second = bench.heard[0].count
        bench.connect([nil, 7])
        bench.run(0.3)
        let sound = bench.heard[0]
        // The old one is gone after 5 ms, and the new one comes at once and is open after another 5 ms.
        #expect(plays(sound[..<first], Self.hertz(3), rate: readerRate))
        #expect(abs(sound[first + fade - 1]) < 1e-6)
        let new = sound[(first + 2 * fade)..<second]
        #expect(SineFit(new, near: Self.hertz(20), rate: readerRate).distance > 60)
        #expect(!sound[(first + fade)..<second].allSatisfy { abs($0) < 0.1 })
        #expect(sound[(second + fade)...].allSatisfy { $0 == 0 })
        #expect(largestStep(sound) < gentleStep(Self.hertz(20), level: 0.5, rate: readerRate))
        let open = Int(0.4 * readerRate)
        let undisturbed = Float(0.5 * 2 * sin(.pi * Self.hertz(7) / readerRate) * 1.002)
        #expect(largestStep(bench.heard[1][open...]) < undisturbed && plays(bench.heard[1], 200, rate: readerRate))
    }

    /// Whoever changes it often and fast gets the last one in the end, and nothing clicks in between.
    @Test func allTheTime() {
        let bench = bench(channels: 128, connect: Array(repeating: nil, count: 64))
        var random = SeededRandom(4)
        bench.run(0.3)
        for _ in 0..<300 {
            bench.connect((0..<64).map { _ in Int.random(in: -1...140, using: &random) })
            bench.run(Double(Int.random(in: 1...6, using: &random)) * 64 / 48_000)
        }
        bench.connect(Array(20..<84))
        bench.run(0.2)
        for output in 0..<64 {
            #expect(largestStep(bench.heard[output]) < gentleStep(1000, level: 0.5))
            #expect(plays(bench.heard[output], Self.hertz(20 + output)))
        }
    }

    /// Together with everything else that closes an output.
    @Test func whileSoundIsMissing() {
        let bench = bench(channels: 4, connect: [0, 1])
        bench.way = { time in time.truncatingRemainder(dividingBy: 0.5) > 0.4 ? nil : 0 }
        var random = SeededRandom(9)
        for _ in 0..<1500 {
            bench.connect([Int.random(in: -1...3, using: &random), 1])
            bench.run(0.004)
        }
        #expect(bench.status.dropouts >= 10)
        #expect(largestStep(bench.heard[0]) < gentleStep(100, level: 0.5))
        #expect(largestStep(bench.heard[1]) < gentleStep(50, level: 0.5))
    }

    @Test func theNamesOfTheChannels() {
        #expect(NetworkChannel(slot: 8, channel: 0) == nil && NetworkChannel(slot: 0, channel: 8) == nil)
        #expect(NetworkChannel(slot: -1, channel: 0) == nil && NetworkChannel(slot: 0, channel: -1) == nil)
        #expect((0..<64).allSatisfy { NetworkChannel($0)?.index == $0 } && NetworkChannel(64) == nil)
        let card = NetworkToCard(rate: 44_100, channels: 4)!
        #expect((0..<4).allSatisfy { card.source(of: $0) == nil })
        card.connect(NetworkChannel(slot: 7, channel: 7), to: 3)
        // There are no such channels.
        for channel in [-1, 4, 200, .max, .min] { card.connect(NetworkChannel(slot: 1, channel: 1), to: channel) }
        #expect(card.source(of: 3) == NetworkChannel(slot: 7, channel: 7) && card.source(of: 0) == nil)
        #expect(card.source(of: 200) == nil && card.source(of: -1) == nil)
        card.connect(nil, to: 3)
        #expect(card.source(of: 3) == nil)

        let other = CardToNetwork(rate: 44_100, channels: 4)!
        let target = NetworkChannel(slot: 2, channel: 1)!
        #expect(other.source(of: target) == nil)
        for (wish, result) in [(3, 3), (4, nil), (0, 0), (-1, nil), (2, 2), (nil, nil)] as [(Int?, Int?)] {
            other.connect(wish, to: target)
            #expect(other.source(of: target) == result)
        }
    }
}
