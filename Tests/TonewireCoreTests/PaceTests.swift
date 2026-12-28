// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 7: reading the speed off a sound card, and sending as fast as it runs. In artificial time.
@Suite struct PaceTests {
    /// A card as it was measured once: how far it is off, and how far its times lie beside the line.
    private struct Card {
        var rate: Double
        var millionths: Double
        var frames = 512.0
        /// Usually, and at most, in nanoseconds.
        var usual: Double
        var most: Double
        var random = SeededRandom(44)
        var frame = 0.0
        /// When the first frame of all was played.
        var time = 5e12

        static let at44 = Card(rate: 44_100, millionths: -9.3, usual: 6_000, most: 46_000)
        static let at48 = Card(rate: 48_000, millionths: -17.6, usual: 3_400, most: 15_800)

        mutating func next() -> (frame: Double, time: Int64) {
            frame += frames
            time += frames / (rate * (1 + millionths / 1e6)) * 1e9
            // Two bells on top of each other, so that a few are far away.
            let angle = cos(2 * .pi * Double.random(in: 0..<1, using: &random))
            let bell = sqrt(-2 * log(.random(in: 1e-9..<1, using: &random))) * angle * usual * 1.25
            return (frame, Int64(time + min(max(bell, -most), most)))
        }
    }

    @Test("Finds the speed of a card", arguments: [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000])
    func findsTheSpeed(rate: Double) throws {
        for millionths in [-200, -9.3, 0, 45, 400] {
            var card = Card.at44
            (card.rate, card.millionths) = (rate, millionths)
            var estimator = try #require(PaceEstimator(rate: rate))
            var (begin, known) = (Int64(0), Int64(0))
            while true {
                let (frame, time) = card.next()
                if begin == 0 { begin = time }
                let fits = estimator.take(frame: frame, time: time)
                #expect(fits)
                guard let speed = estimator.speed else { continue }
                if known == 0 {
                    known = time
                    #expect(abs(speed * 1e6 - millionths) < 3)
                }
                if time - begin > 30 * FrameTime.second {
                    #expect(abs(speed * 1e6 - millionths) < 0.3, "\(speed * 1e6)")
                    break
                }
            }
            #expect((3_900...4_300).contains((known - begin) / FrameTime.millisecond))
        }
    }

    /// The same card at two rates, with the values that were measured. What was right before is wrong now.
    @Test("Another rate is another speed") func anotherRate() throws {
        var card = Card.at44
        var estimator = try #require(PaceEstimator(rate: card.rate))
        for _ in 0..<44_100 * 40 / 512 {
            let (frame, time) = card.next()
            estimator.take(frame: frame, time: time)
        }
        #expect(abs(try #require(estimator.speed) * 1e6 + 9.3) < 0.3)
        // Nobody has said yet that the rate has changed. It must not go on with a number that makes no sense.
        var other = Card.at48
        (other.time, other.frame) = (card.time + 300e6, card.frame)
        var begins = 0
        for _ in 0..<48_000 * 10 / 512 {
            let (frame, time) = other.next()
            if !estimator.take(frame: frame, time: time) { begins += 1 }
            if begins > 0 { #expect(estimator.speed == nil) }
        }
        #expect(begins > 0)
        // A new one finds the other value.
        var new = try #require(PaceEstimator(rate: other.rate))
        for _ in 0..<48_000 * 40 / 512 {
            let (frame, time) = other.next()
            new.take(frame: frame, time: time)
        }
        #expect(abs(try #require(new.speed) * 1e6 + 17.6) < 0.3)
    }

    @Test("Leaves out something, or begins anew: it measures again", arguments: [0.003, 0.5, 30, -1])
    func jumps(seconds: Double) throws {
        var card = Card.at48
        var estimator = try #require(PaceEstimator(rate: card.rate))
        for _ in 0..<2000 {
            let (frame, time) = card.next()
            estimator.take(frame: frame, time: time)
        }
        #expect(estimator.speed != nil)
        if seconds > 0 { card.time += seconds * 1e9 } else { card.frame = 0 }
        var again = false
        for _ in 0..<20 {
            let (frame, time) = card.next()
            let fits = estimator.take(frame: frame, time: time)
            if !fits { again = true }
        }
        #expect(again && estimator.speed == nil)
        for _ in 0..<2000 {
            let (frame, time) = card.next()
            estimator.take(frame: frame, time: time)
        }
        #expect(abs(try #require(estimator.speed) * 1e6 + 17.6) < 0.5)
    }

    @Test func rubbish() throws {
        for rate in [0, -48_000, .nan, .infinity, 7_999, 1e9] { #expect(PaceEstimator(rate: rate) == nil) }
        // So wrong no card is. Perhaps it does not run at the rate that it names.
        var card = Card.at48
        card.millionths = 900
        var estimator = try #require(PaceEstimator(rate: card.rate))
        for _ in 0..<3000 {
            let (frame, time) = card.next()
            estimator.take(frame: frame, time: time)
        }
        #expect(estimator.speed == nil)
        var random = SeededRandom(1)
        for _ in 0..<20_000 {
            let frame = [Double.nan, .infinity, -.infinity, 0, 1e300, -1e300].randomElement(using: &random)!
            estimator.take(frame: frame, time: .random(in: 0...(.max / 2), using: &random))
        }
    }

    // MARK: Sending

    @Test("Without a network clock it sends as fast as the card, without a jump") func sendsAsFast() {
        var clock = SendClock(time: 0, timestamp: 100)
        var (steps, stamp) = ([Double](), clock.timestamp)
        func run(_ count: Int, _ stream: ClockEstimator.Clock?, _ isFresh: Bool, _ pace: Double?) {
            for _ in 0..<count {
                let before = clock.time
                clock.advance(following: stream, isFresh: isFresh, pace: pace)
                steps.append(clock.time - before)
                stamp &+= 48
                #expect(clock.timestamp == stamp && !clock.wantsToJump)
            }
        }
        run(1000, nil, false, nil)
        #expect(steps.allSatisfy { abs($0 - 1e6) < 0.001 })
        run(3000, nil, false, 45e-6)
        #expect(clock.source == .own && abs(steps.last! - 1e6 / (1 + 45e-6)) < 0.01)
        // Never suddenly: 100 millionths per second.
        #expect(zip(steps, steps.dropFirst()).allSatisfy { abs($1 - $0) < 0.11 })
        // A network clock counts more, as long as it is there.
        let network = ClockEstimator.Clock(
            timestamp: clock.timestamp &+ 48, time: Int64(clock.time),
            frameDuration: ClockEstimator.Clock.nominal * (1 - 20e-6))
        run(3000, network, true, 45e-6)
        #expect(clock.source == .stream && abs(steps.last! - 1e6 * (1 - 20e-6)) < 1)
        // It stops: then like the card again. And if the card has gone too, the last speed stays.
        run(3000, network, false, 45e-6)
        #expect(clock.source == .streamLost && abs(steps.last! - 1e6 / (1 + 45e-6)) < 0.01)
        run(1000, network, false, nil)
        #expect(clock.source == .streamLost && abs(steps.last! - 1e6 / (1 + 45e-6)) < 0.01)
        // What cannot be right does not count.
        for wrong in [Double.nan, .infinity, 0.1, -1] {
            run(10, nil, false, wrong)
            #expect(abs(steps.last! - 1e6) < 0.001)
        }
    }
}
