// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio

/// The core of both directions, in artificial time.
@Suite struct BridgeTests {
    private static let rates = [
        8000.0, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000,
    ]

    /// With a clock that is 100 millionths off: clean sound, in the right pitch and level, and never a dropout.
    @Test("Section 7: every rate to every rate of the network and of a card", arguments: rates, [
        44_100.0, 48_000, 96_000, 192_000,
    ])
    func everyRate(rate: Double, readerRate: Double) {
        let hertz = rate < 40_000 ? 0.3 * rate : 10_000
        let bench = TwoClocks(
            from: rate, block: rate < 40_000 ? 160 : 64, to: readerRate, readerBlock: readerRate > 50_000 ? 256 : 64)
        bench.ppm = 100
        bench.sound = { channel, time in 0.5 * sin(2 * .pi * (channel == 0 ? 1000 : hertz) * time) }
        bench.run(4)
        #expect(bench.status.dropouts == 0 && bench.status.isPlaying)
        for (output, wanted) in [(0, 1000.0), (1, hertz)] {
            let fit = SineFit(bench.after(3.5, output).prefix(Int(readerRate / 50)), near: wanted, rate: readerRate)
            let change = decibels(fit.level / 0.5)
            if output == 1 {
                print("""
                    Bridge \(Int(rate)) to \(Int(readerRate)) Hz, \(Int(wanted)) Hz: everything else is \
                    \(fit.distance.text()) dB below it, level \(change.text(2)) dB, delay \(bench.delay.text(2)) ms
                    """)
            }
            #expect(fit.distance > 70 && abs(change) < 0.2 && abs(fit.hertz / wanted - 1) < 500e-6, "\(fit)")
        }
        #expect(largestStep(bench.after(0)) < gentleStep(1000, level: 0.5, rate: readerRate))
    }

    @Test("What the lower rate cannot hold does not come back as a wrong tone", arguments: [
        (96_000.0, 30_000.0), (96_000, 40_000), (192_000, 30_000), (192_000, 60_000), (192_000, 90_000),
    ])
    func noMirrorImages(rate: Double, hertz: Double) {
        let bench = TwoClocks(from: rate)
        bench.sound = { _, time in 0.5 * sin(2 * .pi * hertz * time) }
        bench.run(1)
        #expect(bench.status.isPlaying)
        let rest = bench.after(0.7).map { abs($0) }.max() ?? 1
        #expect(decibels(Double(max(rest, 1e-9)) / 0.5) < -60)
    }

    /// All channels come out equally late, and exactly as late as it says.
    @Test("Section 6: the delay that is shown is the real one, for all channels", arguments: [
        (48_000.0, 64), (44_100, 512), (96_000, 128), (16_000, 320),
    ], [-100.0, 100])
    func equallyLate(_ device: (rate: Double, block: Int), ppm: Double) {
        let bench = TwoClocks(from: device.rate, channels: 4, block: device.block, connect: [3, 0, 1, 2])
        bench.ppm = ppm
        bench.sound = { _, time in 0.5 * sin(2 * .pi * 500 * time) }
        bench.run(20)
        let end = bench.heard[0].count
        #expect((1...3).allSatisfy { bench.heard[$0][(end - 5000)...] == bench.heard[0][(end - 5000)...] })
        // How far it is behind what somebody would have heard at the same moment without it.
        let delay = bench.delay / 1000
        var error = 0.0
        for i in end - 4800..<end {
            let wanted = 0.5 * sin(2 * .pi * 500 * (Double(i) / 48_000 - delay))
            error = max(error, abs(Double(bench.heard[0][i]) - wanted))
        }
        print("""
            Bridge \(Int(device.rate)) Hz, blocks of \(device.block), \(ppm) ppm: delay \((delay * 1000).text(2)) \
            ms, off by \((error / (0.5 * 2 * .pi * 500) * 1000).text(3)) ms
            """)
        #expect(error < 0.5 * 2 * .pi * 500 * 0.0003, "At most 0.3 ms off")
        #expect(bench.status.dropouts == 0)
        // The blocks of both devices, the filter and the reserve, no more.
        #expect(delay < Double(device.block) / device.rate + 2 * 64 / 48_000 + 17 / device.rate + 0.0035)
    }

    /// Also for a long time, while the blocks of the two clocks slowly move past each other.
    @Test("Section 7: five minutes with an unsteady way", arguments: [
        (48_000.0, 64), (48_000, 512), (44_100, 256),
    ], [-90.0, 90])
    func fiveMinutes(_ device: (rate: Double, block: Int), ppm: Double) {
        let bench = TwoClocks(from: device.rate, channels: 1, block: device.block, connect: [0])
        bench.ppm = ppm
        bench.sound = { _, _ in 0.25 }
        var random = SeededRandom(3)
        bench.way = { _ in Double.random(in: 0...0.3, using: &random) }
        bench.run(300)
        #expect(bench.status.dropouts == 0)
        #expect(bench.after(0.5).allSatisfy { abs($0 - 0.25) < 1e-3 })
    }

    /// Runs both ways for as long as somebody wants, without keeping anything.
    private func longRun(
        _ hours: Double, _ way: (from: Double, block: Int, to: Double, readerBlock: Int), ppm: Double
    ) {
        let bench = TwoClocks(
            from: way.from, channels: 1, block: way.block, to: way.to, readerBlock: way.readerBlock, connect: [0])
        bench.ppm = ppm
        bench.sound = { _, time in 0.5 * sin(2 * .pi * 1000 * time) }
        var (last, largest): (Float, Float) = (0, 0)
        var (shortest, longest) = (Double.infinity, 0.0)
        bench.onBlock = { [unowned bench] _, sound in
            for sample in sound {
                largest = max(largest, abs(sample - last))
                last = sample
            }
            if bench.delay > 0 { (shortest, longest) = (min(shortest, bench.delay), max(longest, bench.delay)) }
        }
        // First without the beginning, because undisturbed sound has smaller steps than a fade.
        bench.run(0.5)
        largest = 0
        bench.run(hours * 3600)
        let undisturbed = Float(0.5 * 2 * sin(.pi * 1000 / way.to) * 1.002)
        print("""
            \((hours * 60).text()) minutes, \(Int(way.from)) Hz with \(way.block) to \(Int(way.to)) Hz with \
            \(way.readerBlock), \(ppm) ppm: \(bench.status.dropouts) dropouts, delay \(shortest.text(2)) to \
            \(longest.text(2)) ms
            """)
        #expect(bench.status == BufferStatus(dropouts: 0, delay: bench.status.delay) && bench.status.isPlaying)
        #expect(largest <= undisturbed && shortest == longest)
    }

    @Test("Section 7: ten minutes with clocks that are far apart", arguments: [
        (48_000.0, 48, 48_000.0, 512), (48_000, 48, 96_000, 64), (48_000, 48, 44_100, 1024),
        (48_000, 512, 48_000, 48), (44_100, 256, 48_000, 48), (96_000, 128, 48_000, 48),
    ], [-100.0, 100])
    func tenMinutes(_ way: (Double, Int, Double, Int), ppm: Double) { longRun(1.0 / 6, way, ppm: ppm) }

    @Test("Section 7: eight hours", .enabled(if: ProcessInfo.processInfo.environment["TONEWIRE_HOURS"] != nil),
          arguments: [((48_000.0, 48, 48_000.0, 512), 100.0), ((48_000, 512, 48_000, 48), -100)])
    func manyHours(_ way: (Double, Int, Double, Int), ppm: Double) {
        longRun(Double(ProcessInfo.processInfo.environment["TONEWIRE_HOURS"]!) ?? 8, way, ppm: ppm)
    }

    /// More than it can make up for: then there is a short pause every now and then, but never a click.
    @Test("Section 7: clocks that are too far apart", arguments: [-800.0, 800]) func tooFarApart(ppm: Double) {
        let bench = TwoClocks(from: 48_000, block: 48, to: 48_000, readerBlock: 256)
        bench.ppm = ppm
        bench.run(60)
        let heard = Double(bench.heard[0].count { $0 != 0 }) / Double(bench.heard[0].count)
        #expect((3...15).contains(bench.status.dropouts) && heard > 0.9, "\(bench.status), \(heard)")
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5))
    }

    // MARK: - If something is missing

    /// The writer stands still or is unplugged: gently out. When it is back, gently in again.
    @Test("Section 9: a pause of the writer", arguments: [0.004, 0.03, 0.4, 2], [
        (48_000.0, 48_000.0), (16_000, 48_000), (48_000, 96_000), (192_000, 48_000),
    ])
    func dropout(length: Double, _ rates: (from: Double, to: Double)) {
        // A block with 16 kHz takes 10 ms.
        let length = rates.from == 16_000 ? max(length, 0.011) : length
        let bench = TwoClocks(from: rates.from, block: rates.from == 16_000 ? 160 : 64, to: rates.to)
        bench.way = { time in time > 1 && time < 1 + length ? nil : 0 }
        bench.run(5)
        let sound = bench.heard[0]
        #expect(bench.status.dropouts == 1 && bench.status.isPlaying)
        #expect(largestStep(sound) < gentleStep(1000, level: 0.5, rate: rates.to))
        // It measures for a quarter of a second, then it is heard, and in the gap it is completely silent.
        let silent = sound.enumerated().filter { $1 == 0 }.map { Double($0.offset) / rates.to }
        #expect(silent.contains { $0 > 1.02 && $0 < 1.2 })
        #expect(!silent.contains { $0 > 1 + length + 0.35 && sound[Int(($0 * rates.to).rounded()) + 1] == 0 })
        let fit = SineFit(bench.after(4.5).prefix(Int(rates.to / 50)), near: 1000, rate: rates.to)
        #expect(fit.distance > 70)
        // The other output has never been anywhere else.
        #expect(bench.heard[1] == sound)
    }

    /// The fade really goes over 5 ms, and what sounds in it is what was heard before.
    @Test("Section 9: how it fades") func fadesFor5Milliseconds() {
        let bench = TwoClocks(from: 48_000)
        bench.sound = { _, _ in 0.5 }
        bench.way = { time in time > 1 ? nil : 0 }
        bench.run(2)
        let sound = bench.heard[0]
        let first = sound.firstIndex { $0 != 0 }!, open = sound.firstIndex { abs($0 - 0.5) < 1e-6 }!
        let closing = sound.indices.last { abs(sound[$0] - 0.5) < 1e-6 }!, last = sound.lastIndex { $0 != 0 }!
        #expect((236...240).contains(open - first) && (235...240).contains(last - closing))
        #expect(largestStep(sound) < 0.5 * 1.51 / 240 && largestStep(sound) > 0.5 * 1.49 / 240)
    }

    /// If something comes too late, it takes more delay in small steps, until that is enough.
    @Test("Section 6: takes more delay if it needs it") func takesMore() {
        let bench = TwoClocks(from: 48_000)
        bench.way = { time in
            let place = time.truncatingRemainder(dividingBy: 1)
            return place < 0.008 && time > 1 ? (0.008 - place) * 1000 : 0
        }
        bench.run(2)
        let before = bench.status
        bench.run(10)
        let after = bench.status
        bench.run(10)
        print("8 ms of standstill every second: delay \(bench.delay.text(2)) ms after \(after.dropouts) dropouts")
        #expect(after.dropouts > 1 && after.dropouts < 6 && bench.status == after && bench.delay < 16, "\(before)")
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5))
    }

    /// After a bad time the larger delay stays, as long as anything comes. If the writer was completely gone, it
    /// begins small again.
    @Test("Section 6: forgets the larger delay") func forgetsTheReserve() {
        let bench = TwoClocks(from: 48_000, block: 48)
        bench.run(1)
        let small = bench.delay
        // Twice a second everything is 9 ms late for a moment.
        bench.way = { ($0 * 2).truncatingRemainder(dividingBy: 1) < 0.02 ? 9 : 0 }
        bench.run(6)
        let (large, dropouts) = (bench.delay, bench.status.dropouts)
        #expect(large > small + 5, "\(small) and \(large)")
        bench.way = { _ in 0 }
        bench.run(3)
        #expect(bench.delay == large && bench.status.dropouts == dropouts)

        bench.way = { _ in nil }
        bench.run(1)
        #expect(!bench.status.isPlaying)
        bench.way = { _ in 0 }
        bench.run(2)
        #expect(bench.status.isPlaying && abs(bench.delay - small) < 0.5, "\(bench.delay) instead of \(small)")
        #expect(bench.status.dropouts == dropouts + 1)
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5))
    }

    /// If the way gets longer for good, it goes on after a short silence, no matter by how much.
    @Test("Section 6: the way becomes longer for good", arguments: [3.0, 12, 25, 60, 120])
    func longerWay(milliseconds: Double) {
        let bench = TwoClocks(from: 48_000)
        bench.way = { time in time < 1 ? 0 : milliseconds }
        bench.run(6)
        #expect(bench.status.isPlaying && bench.after(5).contains { abs($0) > 0.49 })
        #expect(bench.after(5).count { $0 == 0 } < 100)
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5))
    }

    /// If nobody asks for a while, nothing overflows, and after that no old sound ever comes.
    @Test("Section 9: a pause of the reader") func nobodyAsks() {
        let bench = TwoClocks(from: 48_000)
        bench.sound = { _, time in time < 1.5 ? 0.1 : 0.3 }
        bench.run(1)
        #expect(bench.status.isPlaying)
        bench.readerIsOn = false
        bench.run(3)
        // Nobody would hear it, so it does not say that it plays.
        #expect(!bench.status.isPlaying)
        let before = bench.heard[0].count
        bench.readerIsOn = true
        bench.run(1)
        let after = bench.heard[0][before...]
        // While it fades in it passes 0.1 for a moment.
        #expect(after.count { abs($0 - 0.1) < 0.002 } < 10 && abs(after.last! - 0.3) < 1e-3)
        #expect(after.first == 0 && largestStep(after) < 0.3 * 1.51 / 240)
        // The writer cannot help it, so it is no dropout.
        #expect(bench.status.dropouts == 0)
    }

    /// Short pauses of the reader too: whatever comes after a hole begins from silence.
    @Test("Section 9: a few blocks of the reader are left out", arguments: [2, 3, 20, 200])
    func readerLeavesOut(blocks: Int) {
        let bench = TwoClocks(from: 48_000)
        bench.sound = { _, _ in 0.5 }
        bench.run(1)
        bench.readerIsOn = false
        bench.run(Double(blocks) * 64 / 48_000 - 0.0005)
        let before = bench.heard[0].count
        bench.readerIsOn = true
        bench.run(1)
        let after = bench.heard[0][before...]
        #expect(after.first == 0 && abs(after.last! - 0.5) < 1e-3)
        #expect(largestStep(after) < 0.5 * 1.51 / 240 && bench.status.dropouts == 0)
    }

    // MARK: - The delay that somebody wants

    @Test("Section 6: the delay can be set, and nothing clicks", arguments: [(48_000.0, 48_000.0), (192_000, 48_000)])
    func minimumDelay(_ rates: (from: Double, to: Double)) {
        let bench = TwoClocks(from: rates.from, to: rates.to)
        bench.run(1)
        let own = bench.delay
        #expect(bench.bridge.minimumDelay == 3_000_000 && own >= 3 && own < 8)
        for (minimum, wanted) in [(20.0, 20.0), (100, 100), (35, 35), (3, own), (60, 60), (own - 0.5, own)] {
            let before = bench.heard[0].count
            bench.bridge.minimumDelay = Int64(minimum * 1e6)
            bench.run(0.5)
            #expect(abs(bench.delay - wanted) < 0.001, "\(bench.delay) instead of \(wanted)")
            // It is only silent for a moment.
            #expect(bench.heard[0][before...].count { $0 == 0 } < Int(0.004 * rates.to))
            // And it is true.
            let end = bench.heard[0].count
            let moment = Double(end - 1) / rates.to - bench.delay / 1000
            #expect(abs(Double(bench.heard[0][end - 1]) - 0.5 * sin(2 * .pi * 1000 * moment)) < 0.05)
        }
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5, rate: rates.to))
        // Nothing was missing.
        #expect(bench.status.dropouts == 0)
        // From 3 to 100 ms, whatever somebody wants.
        for (wish, value) in [(Int64.min, 3), (0, 3), (2_999_999, 3), (100_000_001, 100), (.max, 100)] {
            bench.bridge.minimumDelay = wish
            #expect(bench.bridge.minimumDelay == Int64(value) * 1_000_000)
        }
    }

    /// Somebody pulls at a slider: every value comes, and in the end the last one counts.
    @Test("Section 6: the delay changes all the time") func slider() {
        let bench = TwoClocks(from: 44_100, to: 96_000)
        bench.run(1)
        var random = SeededRandom(8)
        for _ in 0..<300 {
            bench.bridge.minimumDelay = Int64.random(in: 3_000_000...100_000_000, using: &random)
            bench.run(Double.random(in: 0.0007...0.03, using: &random))
        }
        bench.bridge.minimumDelay = 50_000_000
        bench.run(0.5)
        #expect(bench.delay == 50 && bench.status.dropouts == 0)
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5, rate: 96_000))
    }

    // MARK: - Blocks of other sizes

    /// A card may change the size of its blocks while it runs. Another program can cause that.
    @Test("Section 6: larger and smaller blocks", arguments: [true, false]) func otherBlocks(ofReader: Bool) {
        let bench = TwoClocks(from: 48_000, to: 48_000)
        for size in [64, 512, 32, 4096, 128, 1, 2048] {
            if ofReader { bench.readerBlock = size } else { bench.block = size }
            bench.run(1.5)
            #expect(bench.status.isPlaying && bench.after(bench.time - 0.3).count { $0 == 0 } < 20, "\(size)")
        }
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5))
        #expect(bench.status.dropouts <= 6)
    }

    /// Another size every time.
    @Test("Section 6: blocks of any size", arguments: [44_100.0, 48_000, 192_000], [true, false])
    func anyBlocks(cardRate: Double, ofReader: Bool) {
        let bench = TwoClocks(
            from: ofReader ? 48_000 : cardRate, block: 48, to: ofReader ? cardRate : 48_000, readerBlock: 48)
        var random = SeededRandom(5)
        for _ in 0..<4000 {
            let size = Int.random(in: 1...700, using: &random)
            if ofReader { bench.readerBlock = size } else { bench.block = size }
            bench.run(Double(size) / cardRate)
        }
        #expect(bench.status.isPlaying && bench.status.dropouts <= 3, "\(bench.status)")
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5, rate: bench.readerRate))
        let fit = SineFit(bench.heard[0].suffix(2000), near: 1000, rate: bench.readerRate)
        #expect(fit.distance > 70)
    }

    /// An output plays its blocks later than it asks for them. Only then the delay is larger.
    @Test("Section 6: a card that plays later", arguments: [0.005, 0.05, 0.15]) func playsLater(ahead: Double) {
        let usual = TwoClocks(from: 48_000, block: 48, to: 48_000, readerBlock: 256)
        usual.run(2)
        let bench = TwoClocks(from: 48_000, block: 48, to: 48_000, readerBlock: 256)
        bench.ahead = ahead
        bench.run(2)
        #expect(bench.status.dropouts == 0 && abs(bench.delay - usual.delay - ahead * 1000) < 0.001)
        #expect(SineFit(bench.heard[0].suffix(960), near: 1000, rate: 48_000).distance > 70)
    }

    /// A card that knows no time gives 0. Then it counts when it comes, and that may vary a little.
    @Test("Section 6: a card without a time", arguments: [(48_000.0, 48, 96_000.0, 256), (44_100, 256, 48_000, 48)])
    func withoutTime(_ way: (from: Double, block: Int, to: Double, readerBlock: Int)) {
        let bench = TwoClocks(from: way.from, block: way.block, to: way.to, readerBlock: way.readerBlock)
        bench.namesTimes = false
        bench.ppm = 80
        var random = SeededRandom(6)
        bench.way = { _ in Double.random(in: 0...0.4, using: &random) }
        bench.run(30)
        #expect(bench.status.dropouts == 0 && bench.status.isPlaying)
        #expect(SineFit(bench.after(29.8), near: 1000, rate: way.to).distance > 60)
        #expect(largestStep(bench.heard[0]) < gentleStep(1000, level: 0.5, rate: way.to))
    }

    // MARK: - The parts

    /// It holds as many frames as it says, and not one more. Otherwise the writer would overwrite what the reader is
    /// just using.
    @Test("Architecture: the ring is never too full", arguments: [48_000.0, 192_000]) func ringIsFull(rate: Double) {
        let ring = SoundRing(rate: rate, channels: 2, margin: 32)!
        func write(_ frames: Int, _ value: Float) -> Bool {
            let (samples, now) = ([Float](repeating: value, count: frames), Int64(1e9 + Double(end) / rate * 1e9))
            guard ring.begin(frames: frames, time: now, now: now) else { return false }
            for channel in 0..<2 { ring.write(channel, from: samples, stride: 1) }
            ring.end()
            return ring.takeBlock() != nil
        }
        var end = 0
        while end < ring.size {
            #expect(write(4096, 1))
            end += 4096
        }
        #expect(!write(1, 2) && !write(4096, 2))
        #expect((0..<2).allSatisfy { channel in (0..<ring.size).allSatisfy { ring.samples(of: channel)[$0] == 1 } })
        // What is behind the end belongs to the beginning.
        #expect((0..<32).allSatisfy { ring.samples(of: 1)[ring.size + $0] == 1 })
        ring.free(before: 3)
        #expect(!write(4, 3) && write(3, 3) && !write(1, 3))
        #expect((0..<8).map { ring.samples(of: 1)[$0] } == [3, 3, 3, 1, 1, 1, 1, 1])
        #expect((0..<8).map { ring.samples(of: 1)[ring.size + $0] } == [3, 3, 3, 1, 1, 1, 1, 1])
    }

    @Test func fadeNeverJumps() {
        var fade = Fade()
        var levels: [Float] = [0]
        var random = SeededRandom(2)
        for _ in 0..<2000 {
            let up = Bool.random(using: &random)
            for _ in 0..<Int.random(in: 1...400, using: &random) { levels.append(fade.move(up: up, of: 240)) }
        }
        #expect(levels.allSatisfy { (0...1).contains($0) } && levels.contains(1) && levels.contains(0))
        #expect(largestStep(levels) <= 1.5 / 240 + 1e-6)
    }

    @Test func gateLetsOnlyOneIn() {
        let gate = Gate()
        let tries = [gate.enter(), gate.enter()]
        gate.leave()
        let again = gate.enter()
        #expect(tries == [true, false] && again)
    }
}
