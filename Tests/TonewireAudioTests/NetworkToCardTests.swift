// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireNet

/// From the packets to the samples of a card, in artificial time: does it follow the card without a dropout?
@Suite struct NetworkToCardTests {
    @Test("Section 7: a talker with another clock", arguments: [50.0, -50]) func foreignClock(ppm: Double) {
        var random = SeededRandom(5)
        let delays = (0..<997).map { _ in Double.random(in: 0...0.8, using: &random) }
        let talker = TestTalker(channels: 1, ppm: ppm).with { $0.delay = { packet, _ in 0.2 + delays[packet % 997] } }
        let bench = NetworkBench([0: talker, 1: talker.with { $0.ssrc = 2 }], connect: [], ppm: -ppm)
        bench.run(600)
        #expect(bench.status.dropouts == 0 && bench.delays.count > 598 * 750)
        print("Talker with \(ppm) ppm to a card with \(-ppm) ppm: delay \(bench.delay.text(2)) ms after ten minutes")
    }

    @Test("Section 5: lost and swapped packets", arguments: [1, 2]) func loss(streams: Int) {
        var random = SeededRandom(4)
        let lost = Set((0..<300).map { _ in Int.random(in: 0..<30_000, using: &random) })
        let swapped = Set((0..<300).map { _ in Int.random(in: 0..<30_000, using: &random) })
        let troubled = TestTalker(ssrc: 1).with {
            $0.delay = { packet, _ in lost.contains(packet) ? nil : swapped.contains(packet) ? 1.3 : 0.2 }
        }
        let bench = NetworkBench(streams == 1 ? [0: troubled] : [0: troubled, 1: TestTalker(ssrc: 2)])
        bench.run(30)
        print("1 % loss with \(streams) streams: \(bench.status)")
        #expect(bench.status.dropouts <= 1)
        #expect(largestStep(bench.heard[0].dropFirst(5 * 48_000)) <= allowedStep(440, level: 0.5) * 1.02)
    }

    @Test("Section 5: one stream comes and goes, the other does not notice", arguments: [
        (0.0, true), (1.5, true), (6, true), (0, false), (1.5, false), (6, false),
    ])
    func theOtherDoesNotNotice(later: Double, fromTheBeginning: Bool) {
        let second = TestTalker(ssrc: 2).with {
            $0.delay = { _, _ in 0.2 + later }
            $0.isOn = fromTheBeginning
        }
        let bench = NetworkBench([0: TestTalker(ssrc: 1), 1: second])
        bench.run(5)
        bench.forget()
        for isOn in [true, false, true, false] {
            bench.network.talkers[1]!.isOn = isOn
            bench.run(3)
        }
        // If the second one was not there while it measured, and is always later than the first one, the delay may
        // be too short once. Then it takes more.
        let allowed = fromTheBeginning || later == 0 ? 0 : 2
        #expect(bench.status.dropouts <= allowed, "\(bench.status)")
        let step = allowed == 0 ? undisturbedStep(440, level: 0.5) * 1.02 : gentleStep(440, level: 0.5)
        #expect(largestStep(bench.heard[0]) <= step)
    }

    // MARK: - A delay that somebody has chosen

    /// The shortest one, with short blocks that the card wants early, like a real one. The packets are later in
    /// every round, and after five seconds twice as late. What it says about the reserve must be true: as long as
    /// something was left, nobody has heard a gap.
    @Test("At 3 ms there is no gap as long as a reserve is shown", arguments: [1, 2])
    func reserveIsTrue(streams: Int) {
        var random = SeededRandom(UInt64(streams))
        var (whole, said) = (0, 0)
        for step in 0..<16 {
            let jitter = 0.001 + Double(step) * 0.1
            let delays = (0..<997).map { _ in Double.random(in: 0...jitter, using: &random) }
            func talker(_ number: Int) -> TestTalker {
                TestTalker(ssrc: UInt32(number)).with {
                    $0.delay = { 0.1 + delays[$0 * (2 * number + 1) % 997] * ($1 < 5 ? 1 : 2) }
                }
            }
            let bench = NetworkBench(
                Dictionary(uniqueKeysWithValues: (0..<streams).map { ($0, talker($0 + 1)) }), frames: 32)
            bench.ahead = 2
            (bench.card.isMinimumExact, bench.card.minimumDelay) = (true, 3_000_000)
            bench.run(3)
            #expect(bench.status.isPlaying && bench.delay >= 3)
            if step == 0 { #expect(bench.delay == 3) }
            _ = bench.card.takeLeastReserve()
            bench.forget()
            let dropouts = bench.status.dropouts
            for _ in 0..<50 {
                bench.run(0.1)
                let reserve = bench.card.takeLeastReserve() ?? 0
                guard reserve > 0, bench.network.status().late == 0 else {
                    said += 1
                    break
                }
                whole += 1
                #expect(bench.status.dropouts == dropouts, "\(jitter) ms, \(reserve)")
                let step = largestStep(bench.heard[0])
                #expect(step <= undisturbedStep(440, level: 0.5) * 1.02, "\(jitter) ms")
            }
        }
        print("3 ms with \(streams) streams: \(whole) tenths of a second without a gap, \(said) times it said so")
        #expect(whole > 300 && said >= 3)
    }

    /// Too late for the card is too late, even if the receiver could still use it.
    @Test("Packets that come after the card would have needed them are counted", arguments: [2.0, 20, 60])
    func tooLateForTheCard(jam: Double) {
        let talker = TestTalker().with {
            $0.delay = { packet, second in
                0.2 + (second >= 5 ? max(0, jam - (second - 5) * 1000) : 0) + Double(packet % 1000) * 1e-5
            }
        }
        let bench = NetworkBench([0: talker], frames: 64)
        (bench.card.isMinimumExact, bench.card.minimumDelay) = (true, 10_000_000)
        bench.run(4.9)
        #expect(bench.card.takeLate() == 0)
        bench.run(2)
        let late = bench.card.takeLate()
        print("Stuck for \(jam) ms with a delay of 10 ms: \(late) late, \(bench.status.dropouts) dropouts")
        #expect((late > 0) == (jam > 10) && (bench.status.dropouts > 0) == (jam > 10))
        #expect(late <= Int(jam) && bench.network.status().late == 0)
        // After that everything is as before.
        bench.run(2)
        #expect(bench.card.takeLate() == 0 && bench.status.isPlaying)
    }

    // MARK: - Jams

    /// From second 5 on everything is `later` milliseconds late. After `length` seconds everything that is still
    /// underway comes at once.
    private func jam(_ later: Double, _ length: Double) -> @Sendable (Int, Double) -> Double? {
        { _, second in
            let isJammed = second >= 5 && second < 5 + length
            return isJammed ? max(0.2, min(later, (5 + length - second) * 1000 + 0.2)) : 0.2
        }
    }

    @Test("Section 5: a jam is one gap", arguments: [60.0, 120, 300, 1200], [1.0, 2, 3, 4.5])
    func oneGap(later: Double, length: Double) {
        for streams in 1...2 {
            let first = TestTalker(ssrc: 1).with { $0.delay = jam(later, length) }
            let bench = NetworkBench(streams == 1 ? [0: first] : [0: first, 1: first.with { $0.ssrc = 2 }])
            bench.run(4.8)
            let before = bench.delay
            let gaps = bench.gaps(in: 10)
            // Only silent as long as the jam takes, and no larger delay after it.
            #expect(gaps.count == 1 && gaps[0].upperBound <= 5 + length + 0.31, "\(gaps)")
            #expect(bench.delays.last! <= before + 0.5)
            #expect(bench.network.status() == StreamStatus(
                state: .playing, lost: bench.network.status().lost, late: bench.network.status().late))
            #expect(largestStep(bench.heard[0]) < gentleStep(440, level: 0.5))
        }
    }

    @Test("Section 6: many jams do not make the delay large") func manyJams() {
        let one = jam(60, 1.5)
        let bench = NetworkBench([0: TestTalker().with {
            $0.delay = { packet, second in
                one(packet, second < 5 ? second : 5 + (second - 5).truncatingRemainder(dividingBy: 6))
            }
        }])
        bench.run(4.8)
        let before = bench.delay
        bench.run(60)
        #expect(bench.delays.last! <= before + 3.1)
        #expect(largestStep(bench.heard[0]) < gentleStep(440, level: 0.5))
    }

    @Test("Section 6: if the way stays longer, it soon goes on", arguments: [8.0, 12, 14])
    func staysLonger(later: Double) {
        let bench = NetworkBench([0: TestTalker().with { $0.delay = { _, second in second < 5 ? 0.2 : later } }])
        bench.run(4.8)
        let gaps = bench.gaps(in: 40)
        #expect(gaps.count == 1 && gaps[0].upperBound < 5.61, "\(gaps)")
    }

    @Test("Section 5: a jam of one stream, and the other does not notice", arguments: [60.0, 300])
    func jamOfOne(later: Double) {
        let second = TestTalker(ssrc: 2).with { $0.delay = jam(later, 3) }
        let bench = NetworkBench([0: TestTalker(ssrc: 1), 1: second], connect: [0, 8])
        bench.run(4.8)
        let own = bench.gaps(in: 10, channel: 1)
        #expect(own.count == 1 && own[0].upperBound < 8.1, "\(own)")
        // Not a single frame of the other one is missing.
        #expect(largestStep(bench.heard[0]) < undisturbedStep(440, level: 0.5) * 1.02)
        #expect(bench.status.dropouts == 0)
    }

    // MARK: - Everything stops

    /// The cable is out: the receiver gives nothing any more, in the middle of the sound.
    @Test("Section 9: all streams break off", arguments: [44_100.0, 48_000, 96_000, 192_000])
    func breaksOff(rate: Double) {
        let bench = NetworkBench([0: TestTalker()], rate: rate)
        bench.run(3)
        #expect(bench.status.isPlaying)
        bench.network.talkers[0]!.isOn = false
        bench.run(2)
        #expect(!bench.status.isPlaying && bench.status.dropouts == 1)
        #expect(bench.heard[0].suffix(Int(rate)).allSatisfy { $0 == 0 })
        bench.network.talkers[0]!.isOn = true
        bench.run(4)
        #expect(bench.status.isPlaying && bench.status.dropouts == 1)
        #expect(largestStep(bench.heard[0]) < gentleStep(440, level: 0.5, rate: rate))
        let fit = SineFit(bench.heard[0].suffix(Int(rate / 25)), near: 440, rate: rate)
        #expect(fit.distance > 70 && abs(fit.level - 0.5) < 0.001)
    }

    // MARK: - Which channel goes where

    /// Eight streams with eight channels each, and every channel has a pitch of its own.
    @Test("Section 1: all 64 channels, each in its place") func allChannels() {
        @Sendable func hertz(_ index: Int) -> Double { 300 + 50 * Double(index) }
        let talkers = (0..<8).map { slot in (slot, TestTalker(ssrc: UInt32(slot + 1), sound: { channel, frame in
            Int32(0.5 * 8_388_607 * sin(2 * .pi * hertz(slot * 8 + channel) * Double(frame) / 48_000))
        })) }
        // Backwards, one of them twice, and one with nothing.
        let connect: [Int?] = (0..<64).reversed() + [5, nil]
        let bench = NetworkBench(
            Dictionary(uniqueKeysWithValues: talkers), connect: connect, rate: 96_000, frames: 128)
        bench.run(2)
        #expect(bench.status.dropouts == 0 && bench.status.isPlaying)
        for (channel, index) in connect.enumerated() {
            let sound = bench.heard[channel].suffix(4096)
            guard let index else {
                #expect(bench.heard[channel].allSatisfy { $0 == 0 })
                continue
            }
            let fit = SineFit(sound, near: hertz(index), rate: 96_000)
            #expect(fit.distance > 60 && abs(fit.level - 0.5) < 0.005, "Channel \(channel): \(fit)")
            #expect(bench.card.source(of: channel) == NetworkChannel(slot: index / 8, channel: index % 8))
        }
        #expect(bench.heard[64] == bench.heard[58])
    }

    /// The level belongs to the channel of the network, whoever plays it.
    @Test("The levels, also if no card is running") func peaks() {
        let levels: [Double] = [0.1, 0.9, 0.4]
        let talkers = [
            2: TestTalker(channels: 3, sound: { channel, frame in
                Int32(levels[channel] * 8_388_607 * sin(2 * .pi * 1000 * Double(frame) / 48_000))
            }),
        ]
        func peak(_ card: NetworkToCard, _ slot: Int, _ channel: Int) -> Double {
            Double(card.takePeak(of: NetworkChannel(slot: slot, channel: channel)!))
        }
        let network = ReceiverBench(talkers)
        let card = NetworkToCard(rate: 48_000, channels: 2)!
        network.onBlock = { [unowned network] in card.take(SoundBlock($0, of: network.receiver), now: network.now) }
        // Nobody asks for any sound. After a third of a second there is no room any more.
        network.run(4)
        for (channel, level) in levels.enumerated() { #expect(abs(peak(card, 2, channel) - level) < 0.001) }
        #expect(peak(card, 2, 3) == 0 && peak(card, 0, 1) == 0 && !card.status.isPlaying)
        // It starts again every time somebody has asked.
        #expect(peak(card, 2, 1) == 0)
        network.run(0.1)
        #expect(abs(peak(card, 2, 1) - 0.9) < 0.001)
        network.talkers[2]!.isOn = false
        network.run(1)
        _ = peak(card, 2, 1)
        network.run(1)
        #expect(peak(card, 2, 1) == 0)
    }
}
