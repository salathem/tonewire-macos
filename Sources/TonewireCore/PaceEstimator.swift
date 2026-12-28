// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Finds out how fast a sound card really runs, from pairs of a frame and the time at which the card says it
/// was played. No two cards run equally fast, and the same card runs differently at another rate.
///
/// The times are a few millionths of a second beside the truth, in both directions. So a line goes through
/// the middle of the last half minute, and its slope is the speed. Nobody needs to know the position: whoever
/// follows only wants to run as fast.
public struct PaceEstimator: Sendable {
    private struct Point {
        var frame: Double
        var time: Int64
    }

    private static let memory = 30 * FrameTime.second
    /// It says nothing before that. After four seconds it is right to about one millionth.
    private static let minimumSpan = 4 * FrameTime.second
    private static let minimumPoints = 16
    /// So many per second are enough.
    private static let spacing = FrameTime.second / 20
    /// If a pair is so far from the line, the card has left something out, or it has begun anew.
    private static let tolerance = 2_000_000.0
    /// No clock is that wrong. Then it is no clock that anybody should follow.
    private static let limit = 500e-6

    /// Of the card, in frames per second.
    public let rate: Double
    private var points: [Point] = []
    /// So much faster than the clock of this computer: `0.00001` is ten millionths. `nil`: not known yet.
    public private(set) var speed: Double?

    /// `nil`: no sound card has this rate.
    public init?(rate: Double) {
        guard rate.isFinite, (8_000...768_000).contains(rate) else { return nil }
        self.rate = rate
    }

    /// `frame`: as the card counts them. `time`: when it is played, on the `HostClock`. `false`: it does not
    /// fit to what came before, and it begins anew.
    @discardableResult public mutating func take(frame: Double, time: Int64) -> Bool {
        guard frame.isFinite else { return true }
        let new = Point(frame: frame, time: time)
        guard let first = points.first, let last = points.last else {
            points = [new]
            return true
        }
        let expected = (frame - last.frame) / rate * 1e9 / (1 + (speed ?? 0))
        guard time > last.time, frame > last.frame, abs(Double(time - last.time) - expected) < Self.tolerance
        else {
            (points, speed) = ([new], nil)
            return false
        }
        guard time - last.time >= Self.spacing else { return true }
        points.append(new)
        if time - first.time > Self.memory {
            points.removeFirst(points.prefix { time - $0.time > Self.memory }.count)
        }
        if time - points[0].time >= Self.minimumSpan, points.count >= Self.minimumPoints { calculate() }
        return true
    }

    /// The line of the least squares: how much earlier each frame comes than from a card that is exactly
    /// right.
    private mutating func calculate() {
        let origin = points[0]
        func place(_ point: Point) -> (x: Double, y: Double) {
            let x = (point.frame - origin.frame) / rate * 1e9
            return (x, x - Double(point.time - origin.time))
        }
        var (x, y) = (0.0, 0.0)
        for point in points {
            let one = place(point)
            x += one.x / Double(points.count)
            y += one.y / Double(points.count)
        }
        var (both, square) = (0.0, 0.0)
        for point in points {
            let one = place(point)
            both += (one.x - x) * (one.y - y)
            square += (one.x - x) * (one.x - x)
        }
        // The card needs (1 - slope) of our time for one of its own.
        let slope = both / square
        let new = 1 / (1 - slope) - 1
        speed = new.isFinite && abs(new) <= Self.limit ? new : nil
    }
}
