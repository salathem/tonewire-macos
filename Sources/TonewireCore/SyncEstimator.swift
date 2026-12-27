// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Reads a network clock off its Sync messages: which frame has its turn now, and how fast the clock runs
/// (SPEC section 7).
///
/// There are only four or eight of them per second, and some come 100 ms late, but none ever comes too early.
/// So a line goes along the lower edge of the last minute: no message lies below it, and it is as close to
/// all of them as possible. Whatever is late lies above it and does not move it.
///
/// It never asks how long the way through the network is, because that would mean to send something. So the
/// clock it shows is late by the way of the fastest message. In a small wired network that should be below
/// 0.1 ms, and it is the same for everything we send.
public struct SyncEstimator: Sendable {
    /// `offset`: how much our clock is ahead of the network clock, the way through the network included.
    private struct Point {
        var arrival: Int64
        var offset: Int64
    }

    /// Goes through the oldest point, and all numbers count from there. So they stay small and exact.
    private struct Line {
        var origin: Point
        /// At the origin, in nanoseconds.
        var position: Double
        /// How much slower the network clock is than ours.
        var slope: Double

        func height(of point: Point) -> Double {
            Double(point.offset - origin.offset) - position - slope * Double(point.arrival - origin.arrival)
        }
    }

    /// Up to the year 2258. With larger numbers the differences between two of them would no longer fit.
    private static let times = -FrameTime.second * 1_000_000...FrameTime.second * 9_100_000_000
    private static let memory = 60 * FrameTime.second
    /// Even if they are older, it keeps so many. After a pause one single message would be worse than those
    /// before.
    private static let kept = 40
    private static let limit = 512
    /// Of messages that come closer together than this, only the best counts.
    private static let spacing = 50 * FrameTime.millisecond
    private static let minimumPoints = 4
    private static let minimumSpan = 600 * FrameTime.millisecond
    /// Before that the measured speed counts less: from a few messages it would be worse than a guess.
    private static let trustedFrom = 5e9
    /// No clock is that wrong. More means that something else is changing.
    private static let slopeLimit = 300e-6

    /// Whoever is closer to the line than this belongs to it.
    private static let tolerance = 0.5e6
    /// No message is ever this late. It comes from another time.
    private static let neverSoLate = 500e6
    /// So many that agree with each other show that the clock has jumped.
    private static let strangers = 3
    private static let strangersAgree = 120 * FrameTime.millisecond
    /// If it has jumped back a little, that looks like messages that are late. They only convince if all of
    /// them are equally late, or if it takes too long.
    private static let latecomers = 6
    private static let latecomersSpan = 1_200 * FrameTime.millisecond
    private static let latecomersAgree = 300_000
    private static let patience = 5 * FrameTime.second

    private var points: [Point] = []
    private var line: Line?
    /// What came last without a single one in between that fits.
    private var strays: [(point: Point, isFar: Bool)] = []
    /// The last speed that was measured long enough.
    private var knownSlope = 0.0
    public private(set) var clock: ClockEstimator.Clock?
    /// `clock` comes from what arrives now, not from before a jump.
    public private(set) var isCurrent = false

    public init() {}

    /// `time`: what the network clock showed when the message went out, in nanoseconds. `arrival`: when it
    /// came, on our own clock. `true`: it fits, and `clock` is confirmed.
    public mutating func take(_ time: Int64, arrival: Int64) -> Bool {
        guard Self.times.contains(time) else { return false }
        let new = Point(arrival: arrival, offset: arrival - time)
        if let line {
            let height = line.height(of: new)
            // As long as nobody follows it, everything still helps to find the place.
            let lowest = isCurrent ? -Self.tolerance : -Self.neverSoLate
            let isFar = !(lowest...Self.neverSoLate).contains(height)
            if isFar || isCurrent && height > Self.tolerance {
                strays.append((new, isFar))
                if strays.count > 64 { strays.removeFirst() }
                guard let moved = pointsAfterAJump() else { return false }
                (points, strays, isCurrent) = (moved, [], false)
                return calculate()
            }
        }
        strays = []
        guard let last = points.last, new.arrival - last.arrival < Self.spacing else {
            points.append(new)
            return calculate()
        }
        // Overtaken by a later one, or very close to it.
        if new.arrival >= last.arrival, new.offset < last.offset { points[points.count - 1] = new }
        return isCurrent
    }

    /// `nil`: the clock is still the same, as far as anybody can tell.
    private func pointsAfterAJump() -> [Point]? {
        let far = strays.suffix(Self.strangers)
        if far.count == Self.strangers, far.allSatisfy(\.isFar) {
            let offsets = far.map(\.point.offset)
            if offsets.max()! - offsets.min()! <= Self.strangersAgree { return far.map(\.point) }
        }
        let all = strays.map(\.point)
        guard all.count >= Self.latecomers else { return nil }
        let span = all[all.count - 1].arrival - all[0].arrival
        guard span >= Self.latecomersSpan else { return nil }
        let half = all.count / 2
        let (older, newer) = (all[..<half].map(\.offset).min()!, all[half...].map(\.offset).min()!)
        return abs(newer - older) <= Self.latecomersAgree || span >= Self.patience ? all : nil
    }

    private mutating func calculate() -> Bool {
        let newest = points[points.count - 1]
        let old = points.prefix { newest.arrival - $0.arrival > Self.memory }.count
        points.removeFirst(max(points.count - Self.limit, min(old, points.count - Self.kept), 0))

        let origin = points[0]
        let span = newest.arrival - origin.arrival
        var slope = knownSlope
        if points.count >= Self.minimumPoints {
            let measured = min(max(lowerEdge(), -2 * Self.slopeLimit), 2 * Self.slopeLimit)
            // The shorter the time, the less it says.
            let trust = min(1, Double(span) / Self.trustedFrom)
            slope += (measured - slope) * trust * trust
            if trust == 1 { knownSlope = slope }
        }
        var line = Line(origin: origin, position: 0, slope: slope)
        line.position = points.reduce(.infinity) { min($0, line.height(of: $1)) }
        self.line = line
        guard abs(slope) <= Self.slopeLimit else {
            (points, self.line, knownSlope, isCurrent) = ([], nil, 0, false)
            return false
        }
        guard isCurrent || points.count >= Self.minimumPoints && span >= Self.minimumSpan
        else { return false }
        // What the network clock shows when the newest message arrives, and the last frame that began before
        // that.
        let time = newest.arrival - origin.offset - Int64((line.position + slope * Double(span)).rounded())
        let (frame, since) = FrameTime.frame(at: time)
        clock = ClockEstimator.Clock(
            timestamp: frame, time: newest.arrival - Int64((since / (1 - slope)).rounded()),
            frameDuration: ClockEstimator.Clock.nominal / (1 - slope))
        isCurrent = true
        return true
    }

    /// The slope of the line that lies below all points and is as close to them as possible. It touches the
    /// lower edge of the cloud where the middle of all points is.
    private func lowerEdge() -> Double {
        let origin = points[0]
        func place(_ i: Int) -> SIMD2<Double> {
            SIMD2(Double(points[i].arrival - origin.arrival), Double(points[i].offset - origin.offset))
        }
        var corners: [SIMD2<Double>] = []
        var middle = 0.0
        for i in points.indices {
            let new = place(i)
            middle += new.x / Double(points.count)
            // A corner that lies above the way from the one before it to the new one is none.
            while corners.count >= 2 {
                let (a, b) = (corners[corners.count - 2], corners[corners.count - 1])
                guard (b.y - a.y) * (new.x - a.x) >= (new.y - a.y) * (b.x - a.x) else { break }
                corners.removeLast()
            }
            corners.append(new)
        }
        let next = corners.firstIndex { $0.x >= middle } ?? corners.count - 1
        guard next > 0 else { return 0 }
        let (a, b) = (corners[next - 1], corners[next])
        return (b.y - a.y) / (b.x - a.x)
    }
}
