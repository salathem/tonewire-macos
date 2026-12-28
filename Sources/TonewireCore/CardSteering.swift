// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Decides how fast our own virtual sound card should run, so that it stays with the clock of the network, or
/// with another sound card (SPEC section 7). Then nothing has to be converted in between.
///
/// It only calculates. Ask it once per second, and give the result to the driver, which takes over a new
/// speed gently and forgets a wish after ten seconds.
///
/// ```swift
/// var steering = CardSteering()
/// // Once per second. An older driver has no such point.
/// if let millionths = steering.wish(following: source, card: point) { /* set it */ }
/// ```
public struct CardSteering: Sendable {
    /// Whom the card should follow at the moment.
    public enum Source: Sendable {
        /// The clock of a network. Its place counts too, not only its speed: after hours the card is still
        /// where it was at the beginning. Give this only as long as the clock is there.
        case network(PTPClock, ClockEstimator.Clock)
        /// Another sound card. 0.00001 is ten millionths faster than the clock of this computer.
        case speed(Double)
        /// Nobody.
        case none
    }

    /// What the driver says about itself: this frame had its turn at this time, on the `HostClock`.
    public struct Point: Equatable, Sendable {
        public var frame: Int64
        public var time: Int64

        public init(frame: Int64, time: Int64) {
            self.frame = frame
            self.time = time
        }
    }

    /// In millionths. No clock is that wrong, and the driver takes no more.
    public static let limit = 500.0
    /// How much of the distance counts at once, and how much of it for good, per microsecond.
    private static let (atOnce, forGood) = (0.1, 0.0025)
    /// If the card is further away from its place than this, in microseconds, the clock has jumped. Nobody
    /// makes up for that: the card only counts frames, so it chooses its place anew. The same happens once
    /// every 25 hours, when the timestamps begin again, and nobody notices it.
    private static let furthest = 5000.0
    /// The driver has a new point three times per second. If it always says the same, it stands still, or
    /// somebody on the way only remembers an old answer. Then nobody can steer by it.
    private static let stillFor = 3 * FrameTime.second

    /// Where the card was when it began to follow this clock.
    private var start: (clock: PTPClock, distance: Double, frame: Int64, timestamp: UInt32)?
    /// The speed without what is only there to make up for something.
    private var steady = 0.0
    private var last: (point: Point, since: Int64)?
    private var hasMoved = false
    /// Somebody was followed, so there is a speed to go on with.
    private var isFollowing = false
    /// The last wish: so much faster than the clock of this computer, in millionths.
    public private(set) var millionths = 0.0

    public init() {}

    /// How much faster than the clock of this computer the card should run, in millionths. `nil`: set
    /// nothing.
    ///
    /// - Parameters:
    ///   - card: The last point that the driver gave. `nil`: it has none, because it is too old for that.
    ///   - now: On the `HostClock`.
    public mutating func wish(following source: Source, card: Point?, now: Int64) -> Double? {
        guard let card, moves(card, now) else {
            // Whatever it knew about the place of the card is worth nothing after that.
            start = nil
            return nil
        }
        switch source {
        case .network(let name, let clock):
            follow(name, clock, card)
        case .speed(let speed):
            guard speed.isFinite else { return isFollowing ? millionths : nil }
            start = nil
            steady = Self.inRange(speed * 1e6)
            millionths = steady
        case .none:
            // Our streams go on at the last speed of the network too. So both stay together.
            start = nil
            millionths = steady
            return isFollowing ? millionths : nil
        }
        isFollowing = true
        return millionths
    }

    /// Whether the point goes on. The first one alone proves nothing.
    private mutating func moves(_ card: Point, _ now: Int64) -> Bool {
        guard let last, card == last.point else {
            hasMoved = last.map { card.time > $0.point.time && card.frame > $0.point.frame } ?? false
            // Backwards: the driver has begun anew.
            if !hasMoved { start = nil }
            last = (card, now)
            return hasMoved
        }
        if now - last.since >= Self.stillFor { hasMoved = false }
        return hasMoved
    }

    private mutating func follow(_ name: PTPClock, _ clock: ClockEstimator.Clock, _ card: Point) {
        // Which frame of the network had its turn when the card had this one.
        let place = Double(card.time - clock.time) / clock.frameDuration
        guard place.isFinite, abs(place) < 1e9 else { return }
        if let start, start.clock == name {
            // Both only count on from there, so the numbers stay small, however long that was ago.
            let ours = Double(card.frame - start.frame)
            let theirs = Double(clock.timestamp &- start.timestamp) + place - start.distance
            let behind = (theirs - ours) / 48_000 * 1e6
            if abs(behind) <= Self.furthest {
                steady = Self.inRange(steady + Self.forGood * behind)
                millionths = Self.inRange(steady + Self.atOnce * behind)
                return
            }
        }
        start = (name, place, card.frame, clock.timestamp)
        steady = Self.inRange((ClockEstimator.Clock.nominal / clock.frameDuration - 1) * 1e6)
        millionths = steady
    }

    private static func inRange(_ value: Double) -> Double { min(max(value, -limit), limit) }
}
