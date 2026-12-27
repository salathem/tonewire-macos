// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Writes the messages of a network clock, byte by byte as in IEEE 1588-2008. It sends nothing.
package struct TestClock: Sendable {
    package static let identity: UInt64 = 0x0000_5E00_5301_0000

    package var grandmaster: Grandmaster
    package var sender: PTPMessage.Sender
    package var domain: UInt8 = 0
    package var isTwoStep = false
    /// The byte with the version, and the first half of the one before.
    package var version: UInt8 = 2
    package var profile: UInt8 = 0
    /// Powers of two, in seconds: eight `Sync` per second, one `Announce` every two seconds.
    package var syncPower: Int8 = -3
    package var announcePower: Int8 = 1

    package init(identity: UInt64 = Self.identity) {
        grandmaster = Grandmaster(identity: identity)
        sender = PTPMessage.Sender(clock: identity, port: 1)
    }

    /// `time` in nanoseconds, as the clock shows it. Of a two-step clock it is only roughly right in here.
    package func sync(_ sequence: UInt16, sent time: Int64, correction: Int64 = 0) -> [UInt8] {
        header(0, 44, sequence, correction, syncPower) + timestamp(isTwoStep ? time - 1_234_567 : time)
    }

    package func followUp(_ sequence: UInt16, sent time: Int64, correction: Int64 = 0) -> [UInt8] {
        header(8, 44, sequence, correction, syncPower) + timestamp(time)
    }

    package func announce(_ sequence: UInt16) -> [UInt8] {
        let g = grandmaster
        return header(11, 64, sequence, 0, announcePower) + timestamp(0)
            + number(UInt16(bitPattern: g.utcOffset)) + [0, g.priority1, g.clockClass, g.accuracy]
            + number(g.variance) + [g.priority2] + number(g.identity) + number(g.stepsRemoved) + [0xA0]
    }

    /// `correction` in nanoseconds.
    private func header(
        _ kind: UInt8, _ length: UInt16, _ sequence: UInt16, _ correction: Int64, _ power: Int8
    ) -> [UInt8] {
        let flags = (grandmaster.utcOffsetIsValid ? 4 : 0) | (grandmaster.countsSince1970 ? 8 : 0) as UInt8
        var bytes = [profile << 4 | kind, version] + number(length) + [domain, 0]
        bytes += [isTwoStep && kind == 0 ? 2 : 0, flags] + number(UInt64(bitPattern: correction << 16))
        bytes += [0, 0, 0, 0] + number(sender.clock) + number(sender.port) + number(sequence)
        return bytes + [kind == 0 ? 0 : kind == 8 ? 2 : 5, UInt8(bitPattern: power)]
    }

    /// 48 bits for the seconds, 32 for the nanoseconds.
    private func timestamp(_ time: Int64) -> [UInt8] {
        let time = max(0, time)
        return number(UInt64(time / FrameTime.second)).suffix(6) + number(UInt32(time % FrameTime.second))
    }

    private func number(_ value: some FixedWidthInteger) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }
}
