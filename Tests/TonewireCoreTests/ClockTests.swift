// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Section 7 of the SPEC: follow the rate of a stream, without a network clock. In artificial time.
@Suite struct ClockTests {
    private typealias Clock = ClockEstimator.Clock

    /// A talker with its own clock, its way through the network, and our own sender, one millisecond after
    /// the other.
    private final class Pair {
        var estimator = ClockEstimator()
        var clock = SendClock(time: FrameTime.second, timestamp: 4_000_000_000)
        /// The clock of the talker is this many millionths faster.
        var ppm = 0.0
        var isOn = true
        var follows = true
        /// How many milliseconds a packet needs.
        var delay: (Int) -> Double = { _ in 0.2 }
        /// When the next packet of the talker is full, and which timestamp would follow then.
        private(set) var talkerTime = Double(FrameTime.second)
        var talkerTimestamp: UInt32 = 1000
        private var underway: [(arrival: Int64, end: UInt32)] = []
        private var last = Int64.min
        private var packet = 0
        private(set) var steps: [Double] = []
        private(set) var jumps = 0

        /// How many milliseconds our timestamp is off from the one the talker uses at this moment, with the
        /// way of the fastest packet.
        var off: Double {
            // Reckoned from the time of the last full packet.
            let frames = (clock.time - 200_000 - talkerTime) / (Clock.nominal / (1 + ppm / 1e6))
            return (Double(Int32(bitPattern: clock.timestamp &+ 48 &- talkerTimestamp)) - frames) / 48
        }

        func run(_ seconds: Double, then: (Pair) -> Void = { _ in }) {
            for _ in 0..<Int(seconds * 1000) {
                while talkerTime <= clock.time + 2e6 {
                    talkerTime += 48 * Clock.nominal / (1 + ppm / 1e6)
                    talkerTimestamp &+= 48
                    packet += 1
                    if isOn { underway.append((Int64(talkerTime + delay(packet) * 1e6), talkerTimestamp)) }
                }
                underway.sort { $0.arrival < $1.arrival }
                while let first = underway.first, Double(first.arrival) <= clock.time {
                    underway.removeFirst()
                    _ = estimator.take(end: first.end, arrival: first.arrival)
                    last = first.arrival
                }
                let before = clock.time
                if clock.wantsToJump {
                    clock.jump()
                    jumps += 1
                }
                let isFresh = last != .min && clock.time - Double(last) < 1e9
                clock.advance(following: follows ? estimator.clock : nil, isFresh: isFresh)
                steps.append(clock.time - before)
                then(self)
            }
        }

        /// By how many millionths the length of a packet changed at most from one to the next.
        var unrest: Double { zip(steps, steps.dropFirst()).map { abs($1 - $0) }.max()! }
        func forget() { (steps, jumps) = ([], 0) }
    }

    @Test("Section 7: follows a talker that is 80 ppm too fast, then 80 ppm too slow")
    func staysWithTheTalker() {
        var random = SeededRandom(80)
        let jitter = (0..<997).map { _ in Double.random(in: 0...0.8, using: &random) }
        let pair = Pair()
        pair.delay = { 0.2 + jitter[$0 % 997] }
        pair.ppm = 80
        pair.run(3)
        pair.forget()
        var most = 0.0
        pair.run(300) { most = max(most, abs($0.off)) }
        let steady = most
        // Suddenly 160 millionths slower. No real clock does that, but even then it works.
        pair.ppm = -80
        pair.run(300) { most = max(most, abs($0.off)) }
        #expect(steady < 0.05 && most < 0.25, "\(steady) ms, \(most) ms")
        #expect(pair.jumps == 0 && pair.unrest <= 610 && pair.clock.source == .stream)
    }

    @Test("Section 6, case 14: a jam does not move the clock", arguments: [15.0, 60, 300, 1200], [1.0, 2, 3])
    func aJamDoesNotMoveTheClock(late: Double, length: Double) {
        let pair = Pair()
        pair.ppm = 20
        pair.delay = { packet in
            let second = Double(packet) / 1000
            guard second >= 5, second < 5 + length else { return 0.2 }
            return max(0.2, min(late, (5 + length - second) * 1000 + 0.2))
        }
        pair.run(4.5)
        pair.forget()
        var most = 0.0
        pair.run(15) { most = max(most, abs($0.off)) }
        #expect(pair.jumps == 0 && most < 0.2, "\(most) ms")
    }

    @Test func followsIfTheWayStaysLonger() {
        let pair = Pair()
        pair.delay = { $0 < 5000 ? 0.2 : 60.2 }
        pair.run(5)
        pair.forget()
        pair.run(4)
        #expect(pair.jumps == 0 && abs(pair.off) < 0.1)
        pair.run(4)
        #expect(pair.jumps == 1 && abs(abs(pair.off) - 60) < 0.1, "\(pair.off) ms")
    }

    @Test(arguments: [50.0, -50]) func aStallingNetwork(ppm: Double) throws {
        var estimator = ClockEstimator()
        var checked = 0
        for i in 0..<20_000 {
            // In every third quarter of a second everything comes 6 ms too late.
            let punctual = Double(i) * 1e6 / (1 + ppm / 1e6)
            let end = UInt32.max - 100_000 &+ UInt32(i * 48)
            let arrival = Int64(punctual + (i / 250 % 3 == 2 ? 6e6 : 0))
            guard estimator.take(end: end, arrival: arrival), i > 4000 else { continue }
            let clock = try #require(estimator.clock)
            checked += 1
            #expect(abs(Clock.nominal / clock.frameDuration - 1 - ppm / 1e6) < 2e-6)
            #expect(abs(clock.time(of: end) - punctual) < 5000 && clock.timestamp(at: clock.time(of: 77)) == 77)
        }
        #expect(checked > 50)
    }

    @Test func aRestlessNetwork() {
        // Every packet is 0 to 5 ms late. Then no single quarter of a second is exactly right.
        var random = SeededRandom(3)
        let jitter = (0..<9973).map { _ in Double.random(in: 0...5, using: &random) }
        let pair = Pair()
        pair.delay = { 0.2 + jitter[$0 % 9973] }
        pair.ppm = 80
        pair.run(6)
        var speed = 0.0
        var position = 0.0
        pair.run(120) {
            speed = max(speed, abs(Clock.nominal / $0.estimator.clock!.frameDuration - 1 - 80e-6) * 1e6)
            position = max(position, abs($0.off))
        }
        #expect(speed < 40 && position < 0.25, "\(speed) ppm, \(position) ms")
    }

    @Test func theSpeedChangesSlowly() {
        var clock = SendClock(time: 0, timestamp: 0)
        var talker = Clock(timestamp: 48, time: 0, frameDuration: Clock.nominal)
        var steps: [Double] = []
        for i in 0..<4000 {
            // After one second the talker is suddenly 200 millionths faster.
            if i == 1000 {
                talker = Clock(
                    timestamp: clock.timestamp &+ 48, time: Int64(clock.time),
                    frameDuration: Clock.nominal * (1 - 200e-6))
            }
            let before = clock.time
            clock.advance(following: talker, isFresh: true)
            steps.append(clock.time - before)
        }
        // In nanoseconds per packet, which are millionths.
        #expect(zip(steps, steps.dropFirst()).allSatisfy { abs($1 - $0) < 2 })
        #expect(abs(steps.last! - 1e6 * (1 - 200e-6)) < 30)
    }

    @Test func theTalkerGoesAndComesBack() {
        let pair = Pair()
        pair.ppm = 30
        pair.run(5)
        #expect(pair.clock.source == .stream && pair.estimator.isCurrent)
        pair.forget()
        // Gone for two minutes: the last speed goes on.
        pair.isOn = false
        pair.run(120)
        #expect(pair.clock.source == .streamLost && pair.jumps == 0 && abs(pair.off) < 0.5)
        pair.isOn = true
        pair.run(10)
        #expect(pair.clock.source == .stream && pair.jumps == 0 && abs(pair.off) < 0.05 && pair.unrest <= 610)
        // The way becomes 2 ms longer: our clock follows, but never abruptly.
        pair.delay = { _ in 2.2 }
        pair.forget()
        pair.run(20)
        #expect(pair.jumps == 0 && pair.unrest <= 610 && abs(abs(pair.off) - 2) < 0.05, "\(pair.off) \(pair.unrest)")
        pair.delay = { _ in 0.2 }
        pair.run(20)
        pair.forget()
        // Started again, with quite different timestamps: one jump, and only when it is silent.
        pair.talkerTimestamp = 3_000_000_000
        pair.run(0.5)
        #expect(!pair.estimator.isCurrent && pair.estimator.clock != nil && pair.jumps == 0)
        // After a good second it knows the new clock.
        pair.run(2)
        #expect(pair.clock.source == .stream && pair.jumps == 1 && abs(pair.off) < 0.05 && pair.unrest <= 610)
        #expect(pair.estimator.isCurrent)
    }

    @Test func changesTheClock() {
        let pair = Pair()
        pair.ppm = -50
        pair.follows = false
        pair.run(5)
        #expect(pair.clock.source == .own && pair.steps.allSatisfy { abs($0 - 1e6) < 0.001 })
        pair.follows = true
        pair.run(2)
        #expect(pair.clock.source == .stream && pair.jumps == 1 && abs(pair.off) < 0.05)
        pair.follows = false
        pair.run(2)
        #expect(pair.clock.source == .own && pair.jumps == 1)
    }

    @Test func doesNotMakeUpForEverything() {
        var clock = SendClock(time: 0, timestamp: 100)
        #expect(clock.catchUp(to: 99_900_000) == 0 && clock.timestamp == 100)
        let skipped = clock.catchUp(to: 1_000_500_000)
        #expect(skipped == 1001 && clock.time == 1_001_000_000 && clock.timestamp == 100 + 1001 * 48)
    }

    /// The sender stands still, and then it makes up for all of it: the oldest first, nothing left out, a few
    /// at once, and quickly.
    @Test("Section 6: makes up for a stall in small groups", arguments: [3, 13, 27, 90, 98], [false, true])
    func makesUpForAStall(milliseconds: Int, whileItWaits: Bool) {
        var clock = SendClock(time: 0, timestamp: 100)
        var now: Int64 = 0
        var went: [(time: Int64, timestamp: UInt32)] = []
        func send(stuckFor stall: Int64 = 0) {
            now = max(now, clock.turn) + stall
            #expect(clock.catchUp(to: now) == 0)
            went.append((now, clock.timestamp))
            // Eight streams with eight channels take about this long.
            now += 80_000
            clock.advance(following: nil, isFresh: false)
        }
        for _ in 0..<20 { send() }
        #expect(went.enumerated().allSatisfy { $1.time == Int64($0) * FrameTime.millisecond })
        let stall = Int64(milliseconds) * FrameTime.millisecond
        went = []
        if whileItWaits { send(stuckFor: stall) } else { now += stall }
        let begin = went.first?.time ?? now
        while Double(now) - clock.time > 80_000 || went.isEmpty { send() }
        #expect(now - begin <= stall / 4 + FrameTime.millisecond, "\(now - begin)")
        #expect(went.count >= milliseconds && went.enumerated().allSatisfy {
            $1.timestamp == went[0].timestamp &+ UInt32($0 * 48)
        })
        // No more than four at once, however one looks at it.
        for (one, fifth) in zip(went, went.dropFirst(4)) { #expect(fifth.time - one.time >= 700_000) }
        // After that everything is on time again.
        went = []
        for _ in 0..<20 { send() }
        #expect(zip(went, went.dropFirst()).allSatisfy { $1.time - $0.time == FrameTime.millisecond })
    }

    @Test("Architecture: the clocks allocate no memory")
    func neverAllocates() {
        var estimator = ClockEstimator()
        var clock = SendClock(time: FrameTime.second, timestamp: 5_000_000)
        var (updates, jumps, skipped) = (0, 0, 0)
        let allocations = AllocationCounter.count {
            for i in 0..<20_000 {
                // It starts again in the middle, and once we are 130 ms too late.
                let end = UInt32(i * 48) &+ (i < 9000 ? 0 : 1_000_000_000)
                let arrival = FrameTime.second + Int64(i) * FrameTime.millisecond
                if estimator.take(end: end, arrival: arrival) { updates += 1 }
                if clock.wantsToJump {
                    clock.jump()
                    jumps += 1
                }
                clock.advance(following: estimator.clock, isFresh: true)
                _ = clock.turn
                if i == 15_000 { skipped = clock.catchUp(to: Int64(clock.time) + 130_000_000) }
            }
        }
        #expect(allocations == 0)
        // Otherwise this test would prove nothing.
        #expect(updates > 60 && jumps >= 2 && (130...131).contains(skipped), "\(updates) \(jumps) \(skipped)")
    }
}
