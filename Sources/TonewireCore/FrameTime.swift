// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// All times are nanoseconds of a clock that only runs forward. All positions are frames at 48 kHz.
public enum FrameTime {
    public static let rate = 48_000
    public static let millisecond: Int64 = 1_000_000
    public static let second: Int64 = 1_000_000_000

    /// How long this many frames last.
    public static func duration(ofFrames frames: Int64) -> Int64 { frames * 62_500 / 3 }

    /// How many frames fit into this time, rounded.
    static func frames(in duration: Int64) -> Int64 {
        (duration * 3 + (duration < 0 ? -31_250 : 31_250)) / 62_500
    }

    /// Which frame begins at this time of a network clock or has begun just before, and how many nanoseconds
    /// ago. Frame 0 began at time 0, and like in a packet only the lower 32 bits count (`mediaclk:direct=0`).
    ///
    /// Every second begins with a frame. So the seconds and the rest can be converted separately, and no
    /// number ever gets too large or loses anything.
    static func frame(at time: Int64) -> (timestamp: UInt32, since: Double) {
        let rest = (time % second + second) % second
        let seconds = (time - rest) / second
        let (frames, remainder) = (rest * 3).quotientAndRemainder(dividingBy: 62_500)
        return (UInt32(truncatingIfNeeded: seconds &* Int64(rate) &+ frames), Double(remainder) / 3)
    }
}

/// The smallest value of the last two seconds, to within a quarter of a second.
struct SlidingMinimum {
    private static let slotLength = FrameTime.second / 4
    private var slots = InlineArray<8, Int64>(repeating: .max)
    private var current: Int64 = 0

    /// `nil`: nothing has come yet. If nothing new comes, the last value stays.
    var value: Int64? {
        var smallest = Int64.max
        for i in slots.indices { smallest = min(smallest, slots[i]) }
        return smallest == .max ? nil : smallest
    }

    mutating func take(_ value: Int64, at time: Int64) {
        let new = max(time / Self.slotLength, current)
        // Slots that were skipped hold values from more than two seconds ago.
        for i in max(current + 1, new - 7)..<max(current + 1, new + 1) { slots[Int(i & 7)] = .max }
        current = new
        slots[Int(new & 7)] = min(slots[Int(new & 7)], value)
    }
}
