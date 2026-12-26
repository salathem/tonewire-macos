// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What we say about a stream of our own. Name and numbers stay the same across restarts,
/// so that a receiver finds it again (SPEC section 4).
public struct OwnAnnouncement: Sendable {
    /// The clock we follow, as its talker names it (`ptp=IEEE1588-2008:…`).
    /// `nil`: we set the pace ourselves, or we do not know the clock.
    public let clock: String?
    public let id: UInt64
    public let name: String
    public let group: UInt32
    public let port: UInt16
    /// The address it is sent from.
    public let source: UInt32
    /// Must rise with every change, otherwise a receiver may miss it.
    public let version: UInt64

    public static let payloadType: UInt8 = 98

    public init(
        id: UInt64, name: String, group: UInt32, port: UInt16, source: UInt32, clock: String?,
        version: UInt64
    ) {
        self.id = id
        self.group = group
        self.port = port
        self.source = source
        self.clock = clock
        self.version = version
        // One line stays one line, whatever someone types as a name.
        let clean = Announcement.cleaned(name[...])
        self.name = clean.isEmpty ? "Tonewire" : clean
    }

    /// The upper part of the SSRC in every packet. The lowest byte is free, so that the talker
    /// can count its restarts there.
    public static func ssrcBase(for id: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: mixed(id) >> 32) & 0xFFFF_FF00
    }

    /// SAP with SDP. `deletion`: the stream is gone. Then it only says which one.
    public func packet(deletion: Bool) -> [UInt8] {
        // Every version has its own number, and zero would mean "none" (SPEC section 4).
        let hash = UInt16(truncatingIfNeeded: Self.mixed(id) &+ version &* 2) | 1
        var bytes: [UInt8] = [deletion ? 0x24 : 0x20, 0, UInt8(hash >> 8), UInt8(hash & 0xFF)]
        bytes += [24, 16, 8, 0].map { UInt8(source >> UInt32($0) & 0xFF) }
        bytes += Array("application/sdp\0".utf8)
        bytes += Array((deletion ? origin + "\r\n" : sdp).utf8)
        return bytes
    }

    private var origin: String { "o=- \(id >> 1) \(version) IN IP4 \(IPv4.text(source))" }

    public var sdp: String {
        var lines = [
            "v=0",
            origin,
            "s=\(name)",
            "c=IN IP4 \(IPv4.text(group))/1",
            "t=0 0",
            "m=audio \(port) RTP/AVP \(Self.payloadType)",
            "a=rtpmap:\(Self.payloadType) L24/48000/2",
            "a=ptime:1",
        ]
        // `direct=0` means: our timestamps are those of the clock. We only claim that
        // if we have the name of the clock from the stream we follow.
        if let clock {
            lines += ["a=ts-refclk:\(clock)", "a=mediaclk:direct=0"]
        } else {
            lines += ["a=ts-refclk:private", "a=mediaclk:sender"]
        }
        lines.append("a=recvonly")
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Spreads the id evenly, even if someone only counts it up.
    private static func mixed(_ number: UInt64) -> UInt64 {
        var z = number &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
