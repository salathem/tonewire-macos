// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What a talker says about its streams: SAP with SDP inside (SPEC section 4).
///
/// Treat it as a suggestion, not as the truth. Some talkers send another payload type
/// than the one they announce.
public struct Announcement: Equatable, Sendable {
    /// Which stream it is, whatever else changes: its name, its address or its format. From the `o=` line.
    public struct Identity: Hashable, Sendable {
        public let session: UInt64
        /// The address of whoever has created it, as it stands there. Empty: there is none.
        public let origin: String

        public init(session: UInt64, origin: String) {
            self.session = session
            self.origin = origin
        }
    }

    public struct Stream: Equatable, Sendable {
        public let name: String
        public let group: String
        public let port: UInt16
        public let channels: Int
        public let rate: Int
        /// The first one of those it offers that has a name.
        public let format: SampleFormat
        /// The one that belongs to `format`. Some talkers send another one.
        public let payloadType: UInt8
        /// How many formats the description offers, also those without a name. Only with exactly one
        /// may a listener play packets of another payload type, after checking them (SPEC section 2).
        public let offeredFormats: Int
        /// The network clock it follows, as the talker names it (`ptp=IEEE1588-2008:…`).
        /// `nil`: it names none.
        public let clock: String?

        public init(
            name: String, group: String, port: UInt16, channels: Int, rate: Int, format: SampleFormat,
            payloadType: UInt8, offeredFormats: Int = 1, clock: String? = nil
        ) {
            self.name = name
            self.group = group
            self.port = port
            self.channels = channels
            self.rate = rate
            self.format = format
            self.payloadType = payloadType
            self.offeredFormats = offeredFormats
            self.clock = clock
        }

        /// Two streams cannot share it.
        var address: String { "\(group):\(port)" }
    }

    /// Recognises a repeated announcement: its source **and** its hash. The hash alone is not
    /// enough, because one driver was seen using the same one every time (SPEC section 4).
    public let id: UInt64
    /// The address it names as its source.
    public let source: UInt32
    /// The first number in its `o=` line. Together with `source` it says which stream this is, also after
    /// its description has changed. `nil`: there is no such number.
    public let session: UInt64?
    /// The same with the address in that line. `nil`: there is no such number.
    public let identity: Identity?
    /// The talker withdraws it. Then `streams` is empty.
    public let isDeletion: Bool
    public let streams: [Stream]

    /// For the name of the stream, of its clock and of its format.
    private static let nameLimit = 64
    /// No more are taken from one announcement. Usually every stream has its own.
    private static let streamLimit = 32

    /// `nil`: not an announcement, or one we do not understand.
    public init?(_ raw: UnsafeRawBufferPointer) {
        // Only version 1 with IPv4, neither encrypted nor compressed.
        guard raw.count > 8, raw[0] & 0xF3 == 0x20 else { return nil }
        id = (2..<8).reduce(0) { $0 << 8 | UInt64(raw[$1]) }
        source = UInt32(truncatingIfNeeded: id)
        isDeletion = raw[0] & 0x04 != 0
        guard !isDeletion else {
            (session, identity, streams) = (nil, nil, [])
            return
        }
        // The second byte is the length of the authentication data, which nobody here can check.
        var start = 8 + 4 * Int(raw[1])
        guard start < raw.count else { return nil }
        // RFC 2974 puts a zero byte after the payload type. Real devices also write
        // a line break or nothing, or leave the field out (SPEC section 4).
        let payloadType = Array("application/sdp".utf8)
        if raw[start...].starts(with: payloadType) {
            start += payloadType.count
            while start < raw.count, [0, 10, 13].contains(raw[start]) { start += 1 }
        }
        guard raw[start...].starts(with: "v=0".utf8),
              let content = Self.read(String(decoding: raw[start...], as: UTF8.self))
        else { return nil }
        (identity, streams) = content
        session = identity?.session
    }

    /// One `m` line and what follows it.
    private struct Section {
        var group: Substring?
        var port: UInt16?
        var payloadTypes: [Substring] = []
        var formats: [Substring: [Substring]] = [:]
        /// So often it says something else about a payload type it has already explained.
        var contradictions = 0
        var clock: String?
    }

    /// Every line is one letter, an equals sign and the rest. What comes before the first
    /// `m` line applies to all sections.
    private static func read(_ text: String) -> (identity: Identity?, streams: [Stream])? {
        var name = ""
        var identity: Identity?
        var group: Substring?
        var clock: String?
        var sections: [Section] = []
        let lines = text.split { $0.isNewline || $0 == "\0" }
        guard lines.first == "v=0" else { return nil }
        for line in lines.dropFirst() {
            guard line.dropFirst().first == "=" else { continue }
            let rest = line.dropFirst(2)
            let words = rest.split(separator: " ")
            switch line.first {
            case "s" where sections.isEmpty:
                name = cleaned(rest)
            case "o" where sections.isEmpty:
                // `- 4711 1 IN IP4 192.0.2.1`
                identity = words.dropFirst().first.flatMap { UInt64($0) }.map {
                    Identity(session: $0, origin: words.count > 5 ? cleaned(words[5]) : "")
                }
            case "c":
                // `IN IP4 239.69.1.2/32`, the part after the slash may be missing.
                guard words.count == 3, words[1] == "IP4",
                      let address = words[2].split(separator: "/").first
                else { continue }
                if sections.isEmpty { group = address } else { sections[sections.count - 1].group = address }
            case "m":
                // A section we cannot use is kept as an empty one. Otherwise its lines
                // would count for the section before it.
                var section = Section()
                if words.count >= 4, words[0] == "audio", words[2] == "RTP/AVP" {
                    section.port = words[1].split(separator: "/").first.flatMap { UInt16($0) }
                    section.payloadTypes = Array(words[3...])
                }
                sections.append(section)
            case "a" where !sections.isEmpty && rest.hasPrefix("rtpmap:"):
                // `rtpmap:96 L24/48000/8`
                guard words.count == 2 else { continue }
                let payloadType = words[0].dropFirst("rtpmap:".count)
                let format = words[1].split(separator: "/")
                let old = sections[sections.count - 1].formats.updateValue(format, forKey: payloadType)
                if let old, old != format { sections[sections.count - 1].contradictions += 1 }
            case "a" where rest.hasPrefix("ts-refclk:ptp="):
                let named = cleaned(rest.dropFirst("ts-refclk:".count))
                if sections.isEmpty { clock = named } else { sections[sections.count - 1].clock = named }
            default:
                continue
            }
        }
        let streams = sections.compactMap { stream($0, name: name, group: group, clock: clock) }
        return (identity, Array(streams.prefix(streamLimit)))
    }

    /// `nil`: no audio we could receive.
    private static func stream(
        _ section: Section, name: String, group: Substring?, clock: String?
    ) -> Stream? {
        guard let port = section.port, port > 0,
              let address = section.group ?? group, IPv4.isMulticast(address),
              // Announcements live there, never audio. One driver names it as a placeholder
              // (SPEC section 4).
              IPv4.number(address) != SendTarget.announcementGroup,
              let word = section.payloadTypes.first(where: { section.formats[$0] != nil }),
              // A packet has seven bits for it. No packet could ever match a larger number.
              let payloadType = UInt8(word), payloadType < 128,
              let format = section.formats[word], format.count >= 2, let rate = Int(format[1]), rate > 0
        else { return nil }
        let channels = format.count > 2 ? Int(format[2]) : 1
        guard let channels, (1...64).contains(channels) else { return nil }
        return Stream(
            name: name.isEmpty ? String(address) : name,
            group: String(address),
            port: port,
            channels: channels,
            rate: rate,
            format: SampleFormat(name: format[0]),
            payloadType: payloadType,
            offeredFormats: Set(section.payloadTypes).count + section.contradictions,
            clock: section.clock ?? clock
        )
    }

    /// Names end up in a window: nothing invisible, and not endless (SPEC section 4).
    static func cleaned(_ text: Substring) -> String {
        let visible = text.unicodeScalars.map { scalar in
            let category = scalar.properties.generalCategory
            return category == .control || category == .format ? " " : scalar
        }
        let words = String(String.UnicodeScalarView(visible)).split(separator: " ")
        let name = words.joined(separator: " ")
        return name.count > nameLimit ? String(name.prefix(nameLimit)) : name
    }
}
