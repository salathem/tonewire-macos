// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 7: our own sound card runs like the clock of the network. In artificial time.
@Suite struct CardSteeringTests {
    /// A card as our driver has it: it takes over a new speed gently, forgets a wish after ten seconds, and
    /// says three times per second where it is.
    private struct Card {
        static let slew = 29.0
        /// In millionths.
        var speed = 0.0
        private var wish = 0.0
        private var wished = -Double.infinity
        private(set) var frame = 1_000_000.0
        /// In seconds.
        private(set) var time = 5_000.0
        private(set) var point = CardSteering.Point(frame: 1_000_000, time: 5_000 * FrameTime.second)
        private var steps = 0

        var now: Int64 { Int64(time * 1e9) }

        mutating func set(_ wish: Double?) { if let wish { (self.wish, wished) = (wish, time) } }

        mutating func run(_ seconds: Double) {
            let step = 0.01
            for _ in 0..<Int((seconds / step).rounded()) {
                steps += 1
                let aim = time - wished < 10 ? wish : 0
                speed += min(max(aim - speed, -Self.slew * step), Self.slew * step)
                frame += 48_000 * (1 + speed / 1e6) * step
                time += step
                guard steps % 34 == 0 else { continue }
                // Only whole frames, so back to when this one really was.
                let whole = frame.rounded(.down)
                point = .init(frame: Int64(whole), time: Int64((time - (frame - whole) / 48_000) * 1e9))
            }
        }

        /// The driver was loaded anew.
        mutating func beginAnew() {
            (frame, speed, wished) = (0, 0, -.infinity)
            point = .init(frame: 0, time: now)
        }
    }

    /// The clock of a network, read as well as a `NetworkClock` can: a few microseconds beside the truth.
    private struct Network {
        var name: PTPClock
        /// So many seconds more than ours it shows at second 5000.
        var ahead: Double
        var millionths: Double
        var random = SeededRandom(3)

        mutating func reading(at time: Double) -> CardSteering.Source {
            let frames = (time + ahead + (time - 5_000) * millionths / 1e6) * 48_000
            let whole = frames.rounded(.down)
            let duration = ClockEstimator.Clock.nominal / (1 + millionths / 1e6)
            let beside = Double.random(in: -3000...3000, using: &random)
            let slope = Double.random(in: -1e-7...1e-7, using: &random)
            return .network(name, .init(
                timestamp: UInt32(truncatingIfNeeded: Int64(whole)),
                time: Int64(time * 1e9 - (frames - whole) * duration + beside),
                frameDuration: duration * (1 + slope)))
        }
    }

    private let one = PTPClock(identity: TestClock.identity + 1, domain: 0)!
    private let two = PTPClock(identity: TestClock.identity + 2, domain: 0)!

    @Test("Section 7: 30 hours with a clock that runs differently", arguments: [90.0, -90, 17.6, 0, 400])
    func thirtyHours(millionths: Double) {
        var (card, steering) = (Card(), CardSteering())
        var network = Network(name: one, ahead: 80_000, millionths: millionths)
        /// How many microseconds the card is beside the clock, compared with the beginning.
        func beside() -> Double {
            (card.frame - 1_000_000) / 48_000 * 1e6 - (card.time - 5_000) * (1e6 + millionths)
        }
        var (atFirst, later): ([Double], ClosedRange<Double>?) = ([], nil)
        // The timestamps begin again in the meantime.
        for second in 0..<30 * 3600 {
            let source = network.reading(at: card.time)
            card.set(steering.wish(following: source, card: card.point, now: card.now))
            card.run(1)
            // It takes a few seconds until the card has the new speed at all. That much it makes up for.
            let now = beside()
            if second < 600 {
                atFirst.append(now)
            } else {
                later = min(later?.lowerBound ?? now, now)...max(later?.upperBound ?? now, now)
            }
        }
        let place = ((later?.lowerBound ?? 0) + (later?.upperBound ?? 0)) / 2
        let (away, moved) = (atFirst.map { abs($0 - place) }, (later?.upperBound ?? 1e9) - place)
        let settled = (away.lastIndex { $0 > 25 } ?? -1) + 1
        print("""
            A card that follows \(millionths) millionths: up to \((away.max() ?? 0).text()) µs beside its \
            place at first, less than 25 µs after \(settled) s, and ±\(moved.text(2)) µs in 30 hours
            """)
        // One frame lasts 21 µs.
        #expect(moved < 10 && settled < 300 && abs(card.speed - millionths) < 2)
    }

    /// The clock is set anew, another one takes over, there is none for a while, and then a sound card
    /// instead.
    @Test("Another source: the speed changes only as much as it must") func anotherSource() {
        var (card, steering) = (Card(), CardSteering())
        var (largest, last) = (0.0, 50.0)
        func run(_ seconds: Int, _ source: (Double) -> CardSteering.Source) {
            for _ in 0..<seconds {
                let wish = steering.wish(following: source(card.time), card: card.point, now: card.now)
                card.set(wish)
                if let wish {
                    largest = max(largest, abs(wish - last))
                    last = wish
                }
                card.run(1)
            }
        }
        var first = Network(name: one, ahead: 80_000, millionths: 50)
        run(600) { first.reading(at: $0) }
        #expect(largest < 25)
        largest = 0
        first.ahead = 12_345.678
        run(300) { first.reading(at: $0) }
        var second = Network(name: two, ahead: 999, millionths: 50)
        run(300) { second.reading(at: $0) }
        // Nobody is there. It goes on, as our streams do.
        run(300) { _ in .none }
        #expect(abs(card.speed - 50) < 1)
        run(300) { second.reading(at: $0) }
        #expect(largest < 3, "\(largest)")
        run(60) { _ in .speed(-17.6e-6) }
        #expect(abs(card.speed + 17.6) < 0.01)
        // It knows no better.
        run(60) { _ in .speed(.nan) }
        #expect(abs(card.speed + 17.6) < 0.01)
        run(60) { _ in .none }
        #expect(abs(card.speed + 17.6) < 0.01)
        run(60) { _ in .speed(0.01) }
        #expect(card.speed == 500)
        run(60) { _ in .speed(-1) }
        #expect(card.speed == -500)
    }

    @Test("Nothing is set for an old driver, one that stands still, or without anybody to follow")
    func nothingToSet() {
        var (card, steering) = (Card(), CardSteering())
        var network = Network(name: one, ahead: 80_000, millionths: 40)
        func ask(_ point: CardSteering.Point?, _ source: CardSteering.Source? = nil) -> Double? {
            steering.wish(following: source ?? network.reading(at: card.time), card: point, now: card.now)
        }
        #expect(ask(nil) == nil && ask(nil, .speed(1e-5)) == nil)
        // The first point alone could be an old answer that somebody has remembered.
        let old = card.point
        #expect(ask(old) == nil)
        for _ in 0..<20 {
            card.run(1)
            #expect(ask(old) == nil)
        }
        #expect(ask(card.point) != nil)
        // Nobody to follow, and there never was.
        steering = CardSteering()
        for _ in 0..<5 {
            card.run(1)
            #expect(ask(card.point, CardSteering.Source.none) == nil)
            #expect(ask(card.point, .speed(.infinity)) == nil)
        }
        #expect(ask(card.point) != nil)
        // It stops in the middle. Once the same is no reason yet, but soon it is.
        let still = card.point
        card.run(1)
        #expect(ask(still) != nil)
        card.run(5)
        #expect(ask(still) == nil)
        #expect(ask(card.point) != nil)
        // The driver is loaded anew and counts from zero.
        card.run(1)
        card.beginAnew()
        #expect(ask(card.point) == nil)
        card.run(1)
        let wish = ask(card.point)
        #expect(wish.map { abs($0 - 40) < 1 } == true)
    }
}
