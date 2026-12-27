// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 7: how exactly a network clock can be read off a few messages per second. In artificial time.
@Suite struct NetworkTimeTests {
    private typealias Clock = ClockEstimator.Clock

    /// A network clock, its messages on their way, and what we make of them.
    private struct Network {
        var estimator = SyncEstimator()
        /// Messages per second.
        var rate = 8.0
        /// So many millionths faster than our own clock.
        var ppm = 0.0
        /// It gets warmer and colder, once in ten minutes: so many millionths more and less.
        var wander = 0.0
        /// What it shows at the beginning.
        var beginning: Int64 = 1_798_761_600_123_456_789
        /// How many milliseconds a message needs.
        var way: (inout SeededRandom) -> Double
        var random: SeededRandom
        /// At the end of the last `run`, in nanoseconds since the beginning.
        private(set) var elapsed = 0.0
        private var next = 0.0
        /// `false`: the cable is out.
        var isOn = true
        static let start = 40_000 * FrameTime.second

        init(_ seed: UInt64, way: @escaping (inout SeededRandom) -> Double = Network.usualWay) {
            (random, self.way) = (SeededRandom(seed), way)
        }

        /// Nearly always below 0.3 ms. Two of a hundred are up to 100 ms late.
        static func usualWay(_ random: inout SeededRandom) -> Double {
            if Double.random(in: 0..<1, using: &random) < 0.02 {
                return .random(in: 0.5...100, using: &random)
            }
            return min(1, -0.06 * log(.random(in: 0.0001..<1, using: &random)))
        }

        /// What the network clock shows now.
        var time: Int64 {
            let turn = 2 * .pi / 600e9
            let wandered = wander / 1e6 / turn * sin(elapsed * turn)
            return beginning + Int64((elapsed * (1 + ppm / 1e6) + wandered).rounded())
        }
        var now: Int64 { Self.start + Int64(elapsed.rounded()) }

        mutating func run(_ seconds: Double, then: (Network) -> Void = { _ in }) {
            let end = elapsed + seconds * 1e9
            while next <= end {
                elapsed = next
                next += 1e9 / rate
                guard isOn else { continue }
                _ = estimator.take(time, arrival: now + Int64(way(&random) * 1e6))
                then(self)
            }
            elapsed = end
        }

        /// How many milliseconds the clock that we read is late, and by how many millionths it is too fast.
        var error: (position: Double, speed: Double)? {
            guard let clock = estimator.clock else { return nil }
            let (frame, since) = FrameTime.frame(at: time)
            return ((clock.time(of: frame) + since - Double(now)) / 1e6,
                    (Clock.nominal / clock.frameDuration - 1) * 1e6 - ppm)
        }
    }

    @Test("The frame at a time is exact, also for large numbers and beyond 32 bits") func exactFrames() {
        #expect(FrameTime.frame(at: 0) == (0, 0) && FrameTime.frame(at: FrameTime.second) == (48_000, 0))
        // Frame 1 begins after 20833.33 ns.
        #expect(FrameTime.frame(at: 20_833).timestamp == 0 && FrameTime.frame(at: 20_834).timestamp == 1)
        #expect(abs(FrameTime.frame(at: 20_834).since - 2.0 / 3) < 1e-9)
        #expect(FrameTime.frame(at: -1).timestamp == .max)
        // The last frame before the numbers begin again, after a good day.
        let turn = (Int64(1) << 32) * 62_500 / 3
        #expect(FrameTime.frame(at: turn).timestamp == .max && FrameTime.frame(at: turn + 1).timestamp == 0)
        var random = SeededRandom(48)
        for i in 0..<100_000 {
            let range = i % 2 == 0 ? 1_700_000_000_000_000_000...1_900_000_000_000_000_000
                : -FrameTime.second...9_000_000_000 * FrameTime.second
            let time = Int64.random(in: range, using: &random)
            let exact = Int128(time) * 48_000
            let frames = exact / 1_000_000_000 - (exact % 1_000_000_000 < 0 ? 1 : 0)
            let (timestamp, since) = FrameTime.frame(at: time)
            #expect(timestamp == UInt32(truncatingIfNeeded: frames))
            #expect(abs(since - Double(exact - frames * 1_000_000_000) / 48_000) < 1e-6)
            #expect((0..<20_834).contains(since))
        }
    }

    @Test("0.5 ms and 5 ppm after 10 s, 0.2 ms and 1 ppm after 60 s", arguments: [4.0, 8]) func howExact(
        rate: Double
    ) throws {
        var (worst10, worst60, worstLater) = ((0.0, 0.0), (0.0, 0.0), (0.0, 0.0))
        for seed in 0..<100 as Range<UInt64> {
            var network = Network(seed)
            network.rate = rate
            network.ppm = Double(seed) * 2 - 100
            func most(_ worst: (Double, Double)) throws -> (Double, Double) {
                let error = try #require(network.error)
                return (max(worst.0, abs(error.position)), max(worst.1, abs(error.speed)))
            }
            network.run(10)
            worst10 = try most(worst10)
            network.run(50)
            worst60 = try most(worst60)
            network.run(600)
            worstLater = try most(worstLater)
        }
        print("""
            \(Int(rate)) Sync/s, 100 networks, at most: after 10 s \(worst10.0.text(3)) ms and \
            \(worst10.1.text(2)) ppm, after 60 s \(worst60.0.text(3)) ms and \(worst60.1.text(2)) ppm, after \
            660 s \(worstLater.0.text(3)) ms and \(worstLater.1.text(2)) ppm
            """)
        #expect(worst10.0 < 0.5 && worst10.1 < 5 && worst60.0 < 0.2 && worst60.1 < 1)
        #expect(worstLater.0 < 0.2 && worstLater.1 < 1)
    }

    /// Everything from 0 to 0.3 ms is equally likely. Then ten seconds are not always enough for 5 ppm: forty
    /// messages do not say more. After a minute they do.
    @Test func aRestlessNetwork() throws {
        for seed in 0..<50 as Range<UInt64> {
            var network = Network(seed) {
                Double.random(in: 0..<1, using: &$0) < 0.02 ? .random(in: 0.5...100, using: &$0)
                    : .random(in: 0...0.3, using: &$0)
            }
            (network.rate, network.ppm) = (4, 40)
            network.run(10)
            let early = try #require(network.error)
            network.run(50)
            let later = try #require(network.error)
            #expect(abs(early.position) < 0.3 && abs(early.speed) < 30, "\(early)")
            #expect(abs(later.position) < 0.2 && abs(later.speed) < 1, "\(later)")
        }
    }

    /// A device that starts again, counts from when it was switched on, or is set to another time.
    @Test("A jump is noticed within two seconds", arguments: [4.0, 8], [
        -1_798_761_600_000, 86_400_000, -40_000, 900, -900, -300, -20, -2, 2, 20, 300, 7_000_000_000_000,
    ] as [Double])
    func aJump(rate: Double, milliseconds: Double) throws {
        for seed in 0..<20 as Range<UInt64> {
            var network = Network(seed)
            (network.rate, network.ppm) = (rate, 60)
            network.run(5 + Double(seed) * 3.1)
            let before = try #require(network.error)
            #expect(abs(before.position) < 0.5)
            network.beginning += Int64(milliseconds * 1e6)
            network.run(2)
            let after = try #require(network.error)
            #expect(abs(after.position) < 0.5 && network.estimator.isCurrent, "\(seed): \(after)")
            network.run(8)
            let later = try #require(network.error)
            #expect(abs(later.position) < 0.5 && abs(later.speed) < 5, "\(seed): \(later)")
        }
    }

    /// No clock keeps its speed for ever.
    @Test("Stays with a clock that gets warmer and colder") func warmerAndColder() throws {
        var network = Network(11)
        (network.ppm, network.wander) = (-20, 5)
        network.run(60)
        var (most, lost) = (0.0, 0)
        network.run(3600) {
            most = max(most, abs($0.error!.position))
            if !$0.estimator.isCurrent { lost += 1 }
        }
        #expect(most < 0.2 && lost == 0, "\(most) ms")
    }

    /// Late messages, even many at the same time, are no jump.
    @Test("A jam does not move the clock") func aJam() throws {
        for (seed, late) in [2.0, 20, 90, 400].enumerated() {
            var network = Network(UInt64(seed))
            network.ppm = -35
            network.run(30)
            let usual = network.way
            // For one second everything is late, some more and some less. Then all of it comes at once.
            for _ in 0..<20 {
                network.way = { usual(&$0) + late * .random(in: 0.5...1, using: &$0) }
                network.run(1)
                network.way = usual
                var most = 0.0
                network.run(9) { if $0.estimator.isCurrent { most = max(most, abs($0.error!.position)) } }
                #expect(most < 0.2 && network.estimator.isCurrent, "\(late) ms: \(most)")
            }
        }
    }

    /// Single messages that name any time at all, and two devices with the same name. Nobody may follow them.
    @Test func strayTimes() {
        var network = Network(5)
        network.run(20)
        var random = SeededRandom(6)
        for _ in 0..<500 {
            network.run(0.25)
            for _ in 0..<2 {
                let arrival = network.now + 200_000
                let time = Int64.random(in: 0...9_000_000_000_000_000_000, using: &random)
                let fits = network.estimator.take(time, arrival: arrival)
                #expect(!fits)
            }
        }
        #expect(network.estimator.isCurrent && abs(network.error!.position) < 0.2)
        // Numbers that no clock can show do not overflow anything.
        for time in [Int64.min, .min + 1, -9_200_000_000_000_000_000, .max] {
            let fits = network.estimator.take(time, arrival: network.now + 300_000)
            #expect(!fits)
        }
    }

    /// The cable is out for ten minutes. After that nothing jumps, although the first message is late.
    @Test func afterAPause() throws {
        var network = Network(7)
        network.ppm = 70
        network.run(60)
        network.isOn = false
        network.run(600)
        network.isOn = true
        let usual = network.way
        network.way = { _ in 0.4 }
        network.run(0.2)
        network.way = usual
        var most = 0.0
        network.run(60) { most = max(most, abs($0.error!.position)) }
        #expect(network.estimator.isCurrent && most < 0.5, "\(most) ms")
        #expect(abs(try #require(network.error).speed) < 1)
    }

    @Test("Impossibly fast clocks are not followed", arguments: [500.0, -500, 5000])
    func impossiblyFast(ppm: Double) {
        var network = Network(8) { _ in 0.1 }
        network.ppm = ppm
        network.run(20)
        var wrong = 0
        network.run(20) { network in
            guard network.estimator.isCurrent, let clock = network.estimator.clock else { return }
            if abs(1 - Clock.nominal / clock.frameDuration) > 301e-6 { wrong += 1 }
        }
        #expect(wrong == 0)
    }

    /// The whole calculation: whoever follows the clock puts exactly the time of the first frame into the
    /// packet (`mediaclk:direct=0`), when its last frame is over.
    @Test("Section 4: the timestamps are those of the network clock") func timestamps() throws {
        // Shortly before the numbers begin again: that happens every 24.8 hours.
        let turn = (((1_798_761_600 * 48_000) >> 32) + 1) << 32 as Int64
        for beginning in [turn / 48_000 * FrameTime.second - 30 * FrameTime.second, 5 * FrameTime.second] {
            var network = Network(9) { _ in 0 }
            (network.ppm, network.beginning) = (25, beginning)
            var clock = SendClock(time: Network.start, timestamp: 12_345)
            var (jumps, checked, turned) = (0, 0, false)
            for i in 0..<60_000 {
                network.run(0.001)
                if clock.wantsToJump {
                    clock.jump()
                    jumps += 1
                }
                let before = clock.timestamp
                clock.advance(following: network.estimator.clock, isFresh: network.estimator.isCurrent)
                if clock.timestamp < before, jumps > 0 { turned = true }
                guard i > 15_000 else { continue }
                checked += 1
                // What the network clock shows when this packet goes out, and what that means for its first
                // frame.
                let elapsed = (clock.time - Double(Network.start)) * (1 + network.ppm / 1e6)
                let (frame, since) = FrameTime.frame(at: beginning + Int64(elapsed.rounded()))
                let off = Double(Int32(bitPattern: clock.timestamp &+ 48 &- frame)) - since / Clock.nominal
                #expect(abs(off) < 0.6, "\(off) frames")
            }
            #expect(jumps == 1 && checked > 40_000 && clock.source == .stream)
            #expect(turned == (beginning > FrameTime.second * 1000))
        }
    }
}
