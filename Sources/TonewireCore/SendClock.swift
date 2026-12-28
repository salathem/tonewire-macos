// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// When our own packets go out, and which timestamp they carry. All streams we send share one.
///
/// It can follow another clock: the one of a stream, or one that the whole network shares.
public struct SendClock: Sendable {
    public enum Source: Equatable, Sendable {
        /// We set the pace ourselves.
        case own
        /// It follows another clock.
        case stream
        /// The other clock has stopped. It goes on at its last speed.
        case streamLost
    }

    /// Per packet, so 1 ms.
    public static let frames = 48
    private static let pullLimit = 300e-6
    /// No sound card is that wrong.
    private static let paceLimit = 500e-6
    /// The speed itself changes no faster than this: by 100 millionths per second.
    private static let speedChange = 100e-6 * 0.001
    /// If it is this far off, it does not catch up any more but starts anew.
    private static let jumpFrom = 5e6
    /// If it is too late, it makes up for this much: everything goes out late, with the time it belongs to. A
    /// listener with a longer delay than that loses nothing. What is older is left out.
    package static let catchUpLimit = 100 * FrameTime.millisecond
    /// Of any five packets of a stream in a row, the last one goes out at least so much later than the first.
    /// So never more than four go out at once, and then others get their turn. New ones keep coming up in the
    /// meantime, but after a quarter of the time that was lost everything has gone out.
    package static let groupEvery: Int64 = 700_000

    /// This is when the next packet goes out: at the end of its last frame.
    public private(set) var time: Double
    /// Its first frame.
    public private(set) var timestamp: UInt32
    public private(set) var source = Source.own
    /// The clock of the stream is too far away. First it must be silent, then call `jump()`.
    public private(set) var wantsToJump = false
    /// When the last four went out, and which of them is the oldest.
    private var departures = InlineArray<4, Int64>(repeating: .min / 2)
    private var oldest = 0
    private var frameDuration = ClockEstimator.Clock.nominal
    private var followed: ClockEstimator.Clock?

    public init(time: Int64, timestamp: UInt32) {
        self.time = Double(time)
        self.timestamp = timestamp
    }

    /// The next packet. `stream`: its last clock; `nil`: we set the pace ourselves.
    /// `isFresh`: it was confirmed just now.
    ///
    /// `pace`: as long as there is no such clock, it runs so much faster than the clock of this computer, for
    /// example like a sound card. That changes only the speed, never the timestamps.
    public mutating func advance(
        following stream: ClockEstimator.Clock?, isFresh: Bool, pace: Double? = nil
    ) {
        timestamp &+= UInt32(Self.frames)
        wantsToJump = false
        if let pace, !(stream != nil && isFresh), pace.isFinite, abs(pace) <= Self.paceLimit {
            source = followed == nil ? .own : .streamLost
            follow(ClockEstimator.Clock.nominal / (1 + pace))
            time += Double(Self.frames) * frameDuration
            return
        }
        guard let stream else {
            (followed, frameDuration, source) = (nil, ClockEstimator.Clock.nominal, .own)
            time += Double(Self.frames) * frameDuration
            return
        }
        // If nothing comes any more, the last speed goes on, and the position does not count.
        guard isFresh else {
            source = followed == nil ? .own : .streamLost
            time += Double(Self.frames) * frameDuration
            return
        }
        (followed, source) = (stream, .stream)
        follow(stream.frameDuration)
        time += Double(Self.frames) * frameDuration
        let off = stream.time(of: timestamp &+ UInt32(Self.frames)) - time
        guard abs(off) <= Self.jumpFrom else {
            wantsToJump = true
            return
        }
        // Made up for in half a second, and never faster than half a cent.
        let limit = Double(Self.frames) * frameDuration * Self.pullLimit
        time += min(max(off * 0.002, -limit), limit)
    }

    /// Never suddenly, so that nobody hears it.
    private mutating func follow(_ duration: Double) {
        let change = Self.speedChange * frameDuration
        frameDuration += min(max(duration - frameDuration, -change), change)
    }

    /// Takes the timestamp of the stream. When the packet goes out stays the same, so nothing changes
    /// for the sound.
    public mutating func jump() {
        guard wantsToJump, let followed else { return }
        timestamp = followed.timestamp(at: time) &- UInt32(Self.frames)
        wantsToJump = false
    }

    /// When the next packet should go out. Usually that is `time`. If several are late, they go out in small
    /// groups, the oldest first.
    public var turn: Int64 { max(Int64(time), departures[oldest] + Self.groupEvery) }

    /// Right before the packet goes out: leaves out what cannot be made up for any more. Returns how many
    /// packets that is.
    public mutating func catchUp(to now: Int64) -> Int {
        departures[oldest] = now
        oldest = (oldest + 1) % departures.count
        let tooLate = Double(now) - time
        guard tooLate > Double(Self.catchUpLimit) else { return 0 }
        let packets = Int((tooLate / (Double(Self.frames) * frameDuration)).rounded(.up))
        time += Double(packets * Self.frames) * frameDuration
        timestamp &+= UInt32(truncatingIfNeeded: packets * Self.frames)
        return packets
    }
}
