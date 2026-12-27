// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Reads the clock of a talker off its stream: which timestamp has its turn now, and how fast the
/// talker runs. So a listener needs no network clock (SPEC section 7).
///
/// No packet comes too early, but some come too late. So only the most punctual one of every quarter of
/// a second counts, and a line goes through those of the last four seconds. Its slope is the speed.
/// That way the position does not lag behind, even if the talker always runs a little faster or slower
/// than this computer.
///
/// It is the line of the median slope, not that of the least squares: if the network stalls for a
/// quarter of a second, or if the way suddenly becomes longer, the speed must not swing.
public struct ClockEstimator {
    public struct Clock: Equatable, Sendable {
        /// The frame with this timestamp begins at this time.
        public var timestamp: UInt32
        public var time: Int64
        /// How many nanoseconds one frame lasts.
        public var frameDuration: Double

        public static let nominal = 62_500.0 / 3

        public init(timestamp: UInt32, time: Int64, frameDuration: Double) {
            self.timestamp = timestamp
            self.time = time
            self.frameDuration = frameDuration
        }

        /// When the frame with this timestamp begins. Only up to twelve hours away from `timestamp`.
        public func time(of other: UInt32) -> Double {
            Double(time) + Double(Int32(bitPattern: other &- timestamp)) * frameDuration
        }

        /// Which frame begins at this time, rounded to whole frames.
        public func timestamp(at other: Double) -> UInt32 {
            timestamp &+ UInt32(bitPattern: Int32(((other - Double(time)) / frameDuration).rounded()))
        }
    }

    private static let slotLength = FrameTime.second / 4
    private static let slots = 16
    /// It says nothing before that: the slope needs one second until it is right.
    private static let minimumPoints = 4
    /// The position comes from this many of the last points.
    private static let pointsForPosition = 5
    /// No clock is that wrong. More means that something else is changing.
    private static let slopeLimit = 300e-6
    private static let jump = 100 * FrameTime.millisecond
    /// If everything is suddenly later by more than this, it is probably a jam. The old clock stays
    /// valid for that long. More than two seconds means that the talker has started again.
    private static let jamFrom = 2e6
    private static let jamLimit = 2e9
    private static let patience = 5 * FrameTime.second

    /// In every slot: when, and how much later than a perfect clock since the first packet lets us
    /// expect.
    private var points = InlineArray<16, SIMD2<Double>>(repeating: .zero)
    private var count = 0
    private var best = SIMD2<Double>.zero
    private var currentSlot: Int64 = -1
    /// The first packet: the timestamp at its end, and its arrival. Everything counts from here.
    private var first: (timestamp: UInt32, time: Int64)?
    private var furthest: Int64 = 0
    private var lastArrival: Int64 = 0
    /// Since then everything comes later than the clock says.
    private var lateSince: Int64?
    public private(set) var clock: Clock?
    /// `clock` comes from what arrives now, not from before a new start.
    public private(set) var isCurrent = false

    public init() {}

    /// `end`: the timestamp after the last frame of the packet. `true`: there is a new clock.
    public mutating func take(end: UInt32, arrival: Int64) -> Bool {
        guard let first else {
            start(end, arrival)
            return false
        }
        let expected = first.timestamp &+ UInt32(truncatingIfNeeded: furthest)
        let ahead = Int64(Int32(bitPattern: end &- expected))
        guard abs(FrameTime.duration(ofFrames: ahead) - (arrival - lastArrival)) <= Self.jump else {
            // The talker has started again. Until we know its new clock, the old one is valid.
            start(end, arrival)
            return false
        }
        furthest += ahead
        lastArrival = arrival
        let elapsed = arrival - first.time
        let slot = elapsed / Self.slotLength
        let point = SIMD2(Double(elapsed), Double(elapsed - FrameTime.duration(ofFrames: furthest)))
        guard slot != currentSlot else {
            if point.y < best.y { best = point }
            return false
        }
        if currentSlot >= 0 {
            points[count % Self.slots] = best
            count += 1
        }
        currentSlot = slot
        best = point
        guard count >= Self.minimumPoints, let (position, slope) = line() else { return false }
        // A frame that would come after d with a perfect clock comes after (d + position) / (1 - slope).
        let time = (Double(FrameTime.duration(ofFrames: furthest)) + position) / (1 - slope)
        let new = Clock(
            timestamp: end, time: first.time + Int64(time.rounded()), frameDuration: Clock.nominal / (1 - slope))
        if let clock, (Self.jamFrom...Self.jamLimit).contains(Double(new.time) - clock.time(of: end)) {
            let since = lateSince ?? arrival
            lateSince = since
            if arrival - since < Self.patience { return false }
        }
        lateSince = nil
        clock = new
        isCurrent = true
        return true
    }

    private mutating func start(_ end: UInt32, _ arrival: Int64) {
        first = (end, arrival)
        isCurrent = false
        (furthest, lastArrival, count, currentSlot, best) = (0, arrival, 0, 0, .zero)
    }

    /// The line through the points. `nil`: it would be impossibly steep.
    private func line() -> (position: Double, slope: Double)? {
        let available = min(count, Self.slots)
        func point(_ i: Int) -> SIMD2<Double> { points[(count - available + i) % Self.slots] }
        var slopes = Median()
        for i in 0..<available {
            for k in 0..<i { slopes.take((point(i).y - point(k).y) / (point(i).x - point(k).x)) }
        }
        let slope = slopes.value
        guard abs(slope) <= Self.slopeLimit else { return nil }
        var positions = Median()
        for i in max(0, available - Self.pointsForPosition)..<available {
            positions.take(point(i).y - slope * point(i).x)
        }
        return (positions.value, slope)
    }

    /// The middle one of at most 120 values. That is how many pairs there are among 16 points.
    private struct Median {
        private var sorted = InlineArray<120, Double>(repeating: 0)
        private var count = 0

        mutating func take(_ value: Double) {
            var place = count
            while place > 0, sorted[place - 1] > value {
                sorted[place] = sorted[place - 1]
                place -= 1
            }
            sorted[place] = value
            count += 1
        }

        var value: Double {
            count % 2 == 1 ? sorted[count / 2] : (sorted[count / 2 - 1] + sorted[count / 2]) / 2
        }
    }
}
