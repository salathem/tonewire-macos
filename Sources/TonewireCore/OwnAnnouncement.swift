// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What we say about a stream of our own. Name and numbers stay the same across restarts,
/// so that a receiver finds it again (SPEC section 4).
public struct OwnAnnouncement: Equatable, Sendable {
    public let id: UInt64
    public let name: String
    public let target: SendTarget
    /// The address it is sent from.
    public let source: UInt32
    public let format: SampleFormat
    public let channels: Int
    public let clock: OwnClock
    /// Must rise with every change, otherwise a receiver may miss it.
    public let version: UInt64

    public static let payloadType: UInt8 = 98

    /// `nil`: this target is not for audio, or we may not send this format. Allowed are L24 and L16
    /// with 1 to 8 channels, always at 48 kHz and in packets of 1 ms (SPEC section 2).
    public init?(
        id: UInt64, name: String, target: SendTarget, source: UInt32, format: SampleFormat, channels: Int,
        clock: OwnClock, version: UInt64
    ) {
        guard !target.isForAnnouncements, [.l24, .l16].contains(format), (1...8).contains(channels)
        else { return nil }
        self.id = id
        self.target = target
        self.source = source
        self.format = format
        self.channels = channels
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

    /// The session number, the first one in the `o=` line. It stays the same for ever.
    public static func session(for id: UInt64) -> UInt64 { id >> 1 }

    /// How long to wait until the next announcement: ten seconds, plus or minus a random tenth. Only if there
    /// are more than a hundred announcements on the network, it is longer, so that all of them together stay
    /// near 40,000 bit/s.
    ///
    /// RFC 2974 and our first draft say 4000 bit/s. With 40 streams that was one announcement in 20 to 40
    /// seconds, and a console that had chosen the stream left its group now and then for a few seconds.
    /// For a wired network even ten times as much is nothing. That console forgets a stream after 40 seconds
    /// without one, so with a tenth two may get lost in a row.
    ///
    /// `announcements`: how many there are at the moment, ours included. `bytes`: how long this one is.
    /// The others are taken to be as long, like in RFC 2974.
    public static func pause(
        announcements: Int, bytes: Int, using random: inout some RandomNumberGenerator
    ) -> Int64 {
        let bits = 8 * Int64(bytes) * Int64(announcements)
        let usual = max(10 * FrameTime.second, bits * FrameTime.second / 40_000)
        return usual + Int64.random(in: -usual / 10...usual / 10, using: &random)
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

    private var origin: String { "o=- \(Self.session(for: id)) \(version) IN IP4 \(IPv4.text(source))" }

    public var sdp: String {
        let lines = [
            "v=0",
            origin,
            "s=\(name)",
            "c=IN IP4 \(IPv4.text(target.group))/\(target.timeToLive)",
            "t=0 0",
            "m=audio \(target.port) RTP/AVP \(Self.payloadType)",
            "a=rtpmap:\(Self.payloadType) \(format.name)/\(FrameTime.rate)/\(channels)",
            "a=ptime:1",
        ] + clock.lines + ["a=recvonly"]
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
