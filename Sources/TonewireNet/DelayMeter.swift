// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// The longest delay of this second and the one before. So a single late block can be seen for a while, and
/// is then forgotten.
struct DelayMeter {
    private var second: Int64 = -2
    private var longest: Int64 = 0
    private var longestBefore: Int64 = 0

    mutating func take(_ delay: Int64, at now: Int64) {
        let new = now / FrameTime.second
        if new != second {
            longestBefore = new == second + 1 ? longest : 0
            longest = 0
            second = new
        }
        longest = max(longest, delay)
    }

    /// `nil`: nothing went out in this time.
    func value(at now: Int64) -> Int64? {
        switch now / FrameTime.second - second {
        case ...0: max(longest, longestBefore)
        case 1: longest
        default: nil
        }
    }
}
