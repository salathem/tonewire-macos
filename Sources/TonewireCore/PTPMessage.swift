// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// A message of a network clock (PTPv2, IEEE 1588-2008), checked and read. Only the three kinds that a
/// listener needs: `Sync` and `Follow_Up` say what time it is, `Announce` says whose time that is.
///
/// Everything in it comes from the network, so nothing in it is trusted.
public struct PTPMessage: Equatable, Sendable {
    /// Who sends it: a clock, and which of its ports. That need not be the clock that sets the time.
    public struct Sender: Hashable, Sendable {
        public var clock: UInt64
        public var port: UInt16

        public init(clock: UInt64, port: UInt16) {
            self.clock = clock
            self.port = port
        }
    }

    public enum Content: Equatable, Sendable {
        /// When it went out, in nanoseconds. `nil`: that comes afterwards in a `Follow_Up` (two-step clock).
        case sync(sent: Int64?)
        /// When the `Sync` with the same sequence number went out.
        case followUp(sent: Int64)
        case announce(Grandmaster)
    }

    /// Several clocks may share a network, each of them in a domain of its own.
    public let domain: UInt8
    public let sender: Sender
    public let sequence: UInt16
    /// What devices on the way ask to be added to the time, in nanoseconds. For a two-step clock both
    /// messages have some.
    public let correction: Int64
    /// How long it is until the next one of this kind, in nanoseconds. `nil`: it does not say, or nothing
    /// sensible.
    public let interval: Int64?
    public let content: Content

    private static let header = 34
    /// Until the year 2255. Anything above that is nonsense, and would not fit into the numbers we use.
    private static let secondsLimit: UInt64 = 9_000_000_000

    /// `nil`: another kind of message, another version, or a broken one.
    public init?(_ raw: UnsafeRawBufferPointer) {
        // The upper halves of the first two bytes belong to other profiles and to version 2.1.
        guard raw.count >= Self.header, raw[1] & 0x0F == 2 else { return nil }
        func number(_ start: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(0) { $0 << 8 | UInt64(raw[start + $1]) }
        }
        let kind = raw[0] & 0x0F
        // There may be padding after the message, but it must be there as a whole.
        let length = Int(number(2, 2))
        // Never as a range: with a packet that is too short, its end would come before its beginning.
        guard let needed = [0: 44, 8: 44, 11: 64][kind], length >= needed, length <= raw.count
        else { return nil }
        // Not from a clock that only stands by.
        guard raw[6] & 0x01 == 0 else { return nil }
        let isTwoStep = raw[6] & 0x02 != 0
        // In parts of 2^-16 nanoseconds. The largest number means that it does not fit.
        let correction = Int64(bitPattern: number(8, 8))
        guard correction != .max else { return nil }

        let (seconds, nanoseconds) = (number(34, 6), number(40, 4))
        let sent = seconds <= Self.secondsLimit && nanoseconds < 1_000_000_000
            ? Int64(seconds) * FrameTime.second + Int64(nanoseconds) : nil
        switch kind {
        case 0:
            guard isTwoStep || sent != nil else { return nil }
            content = .sync(sent: isTwoStep ? nil : sent)
        case 8:
            guard let sent else { return nil }
            content = .followUp(sent: sent)
        default:
            let grandmaster = Grandmaster(
                priority1: raw[47], clockClass: raw[48], accuracy: raw[49], variance: UInt16(number(50, 2)),
                priority2: raw[52], identity: number(53, 8), stepsRemoved: UInt16(number(61, 2)),
                utcOffset: Int16(bitPattern: UInt16(number(44, 2))), utcOffsetIsValid: raw[7] & 0x04 != 0,
                countsSince1970: raw[7] & 0x08 != 0)
            // Nobody is called that. And after 255 devices the message goes round in circles.
            guard ![0, .max].contains(grandmaster.identity), grandmaster.stepsRemoved < 255
            else { return nil }
            content = .announce(grandmaster)
        }
        domain = raw[4]
        sender = Sender(clock: number(20, 8), port: UInt16(number(28, 2)))
        sequence = UInt16(number(30, 2))
        self.correction = correction >> 16
        // As a power of two, in seconds. The standard has nothing beyond 1/128 of a second and 16 seconds.
        let power = Int8(bitPattern: raw[33])
        interval = switch power {
        case -7..<0: FrameTime.second >> Int64(-power)
        case 0...4: FrameTime.second << Int64(power)
        default: nil
        }
    }
}

/// The clock that sets the time in a network, as an `Announce` describes it.
public struct Grandmaster: Equatable, Sendable {
    /// What the user has set, the lower the better.
    public var priority1: UInt8
    /// How good it is, the lower the better: what it follows itself, how exact it is, and how steady.
    public var clockClass: UInt8
    public var accuracy: UInt8
    public var variance: UInt16
    /// What the user has set, for clocks that are equally good.
    public var priority2: UInt8
    public var identity: UInt64
    /// How many devices are between it and whoever has sent the message.
    public var stepsRemoved: UInt16
    /// How many seconds its time is ahead of the time of day (TAI minus UTC). A stream does not need that.
    public var utcOffset: Int16
    public var utcOffsetIsValid: Bool
    /// `false`: it counts from any moment, for example from when it was switched on. That is just as good.
    public var countsSince1970: Bool

    public init(
        priority1: UInt8 = 128, clockClass: UInt8 = 248, accuracy: UInt8 = 0xFE, variance: UInt16 = 0xFFFF,
        priority2: UInt8 = 128, identity: UInt64, stepsRemoved: UInt16 = 0, utcOffset: Int16 = 37,
        utcOffsetIsValid: Bool = false, countsSince1970: Bool = false
    ) {
        self.priority1 = priority1
        self.clockClass = clockClass
        self.accuracy = accuracy
        self.variance = variance
        self.priority2 = priority2
        self.identity = identity
        self.stepsRemoved = stepsRemoved
        self.utcOffset = utcOffset
        self.utcOffsetIsValid = utcOffsetIsValid
        self.countsSince1970 = countsSince1970
    }

    /// In which order all devices in a network choose the clock they follow. Whoever comes first wins (the
    /// comparison of IEEE 1588-2008 without its special cases). If two devices pass on the same clock, the
    /// shorter way counts.
    func isBetter(than other: Grandmaster) -> Bool { rank.lexicographicallyPrecedes(other.rank) }

    private var rank: [UInt64] {
        [
            UInt64(priority1), UInt64(clockClass), UInt64(accuracy), UInt64(variance), UInt64(priority2),
            identity, UInt64(stepsRemoved),
        ]
    }
}
