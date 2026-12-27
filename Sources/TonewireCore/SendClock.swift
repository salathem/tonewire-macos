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
    /// The speed itself changes no faster than this: by 100 millionths per second.
    private static let speedChange = 100e-6 * 0.001
    /// If it is this far off, it does not catch up any more but starts anew.
    private static let jumpFrom = 5e6
    /// If it is too late, it makes up for this much.
    private static let catchUpLimit = 5e6

    /// This is when the next packet goes out: at the end of its last frame.
    public private(set) var time: Double
    /// Its first frame.
    public private(set) var timestamp: UInt32
    public private(set) var source = Source.own
    /// The clock of the stream is too far away. First it must be silent, then call `jump()`.
    public private(set) var wantsToJump = false
    private var frameDuration = ClockEstimator.Clock.nominal
    private var followed: ClockEstimator.Clock?

    public init(time: Int64, timestamp: UInt32) {
        self.time = Double(time)
        self.timestamp = timestamp
    }

    /// The next packet. `stream`: its last clock; `nil`: we set the pace ourselves.
    /// `isFresh`: it was confirmed just now.
    public mutating func advance(following stream: ClockEstimator.Clock?, isFresh: Bool) {
        timestamp &+= UInt32(Self.frames)
        wantsToJump = false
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
        let change = Self.speedChange * frameDuration
        frameDuration += min(max(stream.frameDuration - frameDuration, -change), change)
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

    /// Takes the timestamp of the stream. When the packet goes out stays the same, so nothing changes
    /// for the sound.
    public mutating func jump() {
        guard wantsToJump, let followed else { return }
        timestamp = followed.timestamp(at: time) &- UInt32(Self.frames)
        wantsToJump = false
    }

    /// Leaves out what cannot be made up for any more. Returns how many packets that is.
    public mutating func catchUp(to now: Int64) -> Int {
        let tooLate = Double(now) - time
        guard tooLate > Self.catchUpLimit else { return 0 }
        let packets = Int((tooLate / (Double(Self.frames) * frameDuration)).rounded(.up))
        time += Double(packets * Self.frames) * frameDuration
        timestamp &+= UInt32(truncatingIfNeeded: packets * Self.frames)
        return packets
    }
}
