// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

extension NetworkClock {
    /// For whatever else should run as fast as this clock, for example our sound card. `nil`: there is none
    /// right now. Any thread may ask.
    package func clock(at now: Int64) -> ClockEstimator.Clock? {
        reading(at: now).flatMap { $0.isFresh ? $0.clock : nil }
    }
}
