// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// The clock of this computer, in nanoseconds. It only runs forward.
///
/// The arrival of packets is measured with it, and Core Audio uses the same one, but counts in ticks.
public enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase
    }()

    public static var now: Int64 { time(ofTicks: mach_absolute_time()) }

    public static func time(ofTicks ticks: UInt64) -> Int64 {
        Int64(ticks * UInt64(timebase.numer) / UInt64(timebase.denom))
    }

    public static func ticks(at time: Int64) -> UInt64 {
        UInt64(max(0, time)) * UInt64(timebase.denom) / UInt64(timebase.numer)
    }
}
