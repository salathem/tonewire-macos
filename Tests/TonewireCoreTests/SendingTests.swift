// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
@testable import TonewireCore

/// Where we may send, and what we say about our own streams. Only the calculation.
@Suite struct SendingTests {
    /// Stands for the groups another device in the same installation sends to.
    private let reserved = address("239.100.0.0")...address("239.100.255.255")

    private func target(_ group: String, port: UInt16 = 5004) -> SendTarget? {
        SendTarget(group: address(group), port: port, reserved: reserved)
    }

    @Test func sendsOnlyWhereItIsAllowed() {
        for good in ["239.69.1.2", "239.0.0.1", "239.99.255.255", "239.101.0.0", "239.254.9.9"] {
            #expect(SendTarget.isAllowed(address(good), reserved: reserved), "\(good)")
            #expect(target(good)?.isAllowed == true, "\(good)")
        }
        for bad in [
            "239.100.10.1", "239.100.0.0", "239.100.255.255", "239.255.0.0", "239.255.255.255", "224.0.1.129",
            "224.0.0.1", "238.1.1.1", "240.0.0.1", "192.0.2.7", "255.255.255.255", "0.0.0.0",
        ] {
            #expect(!SendTarget.isAllowed(address(bad), reserved: reserved), "\(bad)")
            #expect(target(bad) == nil, "\(bad)")
        }
        // Every other first number, including this computer itself and all private networks.
        for first in 0...255 as ClosedRange<UInt32> where first != 239 {
            #expect(!SendTarget.isAllowed(first << 24 | 1, reserved: nil), "\(first)")
        }
        // Where another device sends, we never do.
        #expect((0...255).allSatisfy { target("239.100.\($0).7") == nil })
        // Without such a device its groups are free, and nothing else changes.
        #expect(SendTarget(group: address("239.100.10.1"), port: 5004, reserved: nil)?.isAllowed == true)
        #expect(SendTarget(group: address("239.255.0.0"), port: 5004, reserved: nil) == nil)
        // Never to the ports of the network clock, and never audio to the one for announcements.
        for port in [0, 319, 320, 9875] as [UInt16] { #expect(target("239.69.1.2", port: port) == nil) }
        #expect(SendTarget(announcementsTo: 9875).isAllowed)
        #expect(SendTarget(announcementsTo: 9875).group == address("239.255.255.255"))
    }

    @Test func suggestsOnlyWhatIsAllowed() {
        var random = SeededRandom(1)
        var all: Set<UInt32> = []
        for _ in 0..<20_000 { all.insert(SendTarget.suggestion(using: &random)) }
        #expect(all.allSatisfy { group in
            SendTarget.isAllowed(group, reserved: reserved) && group >> 16 == address("239.69.0.0") >> 16
                && (1...254).contains(group & 255)
        })
        #expect(all.count > 15_000)
        #expect(IPv4.text(address("239.69.7.250")) == "239.69.7.250")
    }

    private func own(
        _ name: String = "In-ear café", clock: String? = nil, id: UInt64 = 42, version: UInt64 = 3_976_000_000
    ) -> OwnAnnouncement {
        OwnAnnouncement(
            id: id, name: name, group: address("239.69.7.250"), port: 5004, source: address("192.0.2.7"),
            clock: clock, version: version)
    }

    @Test func ourAnnouncementCanBeRead() throws {
        let here = try #require(readAnnouncement(own().packet(deletion: false)))
        let gone = try #require(readAnnouncement(own().packet(deletion: true)))
        #expect(here.streams == [
            .init(name: "In-ear café", group: "239.69.7.250", port: 5004, channels: 2, rate: 48_000, isL24: true,
                  clock: nil),
        ])
        #expect(gone.isDeletion && gone.id == here.id && here.source == address("192.0.2.7"))
        // The same id always gives the same numbers, another id gives others.
        #expect(own().packet(deletion: false) == own().packet(deletion: false))
        #expect(readAnnouncement(own(id: 43).packet(deletion: false))?.id != here.id)
        #expect(OwnAnnouncement.ssrcBase(for: 42) == OwnAnnouncement.ssrcBase(for: 42))
        #expect(OwnAnnouncement.ssrcBase(for: 42) != OwnAnnouncement.ssrcBase(for: 43))
        #expect(OwnAnnouncement.ssrcBase(for: 42) & 0xFF == 0)
    }

    /// SPEC section 4, RFC 2974 and RFC 8866: whoever changes something says so with a new hash
    /// and a higher version. The session number stays.
    @Test func everyVersionHasItsOwnHash() throws {
        func hash(_ bytes: [UInt8]) -> Int { Int(bytes[2]) << 8 | Int(bytes[3]) }
        for id in [0, 42, .max] as [UInt64] {
            let hashes = (0..<1000).map {
                hash(own(id: id, version: 3_976_000_000 + $0).packet(deletion: false))
            }
            #expect(Set(hashes).count == 1000 && !hashes.contains(0))
        }
        // Who it is stays the same, only the version rises.
        let line = "o=- 21 3976000000 IN IP4 192.0.2.7\r\n"
        #expect(own().sdp.hasPrefix("v=0\r\n" + line))
        let next = own(clock: "ptp=x", version: 3_976_000_001).sdp
        #expect(next.contains("o=- 21 3976000001 IN IP4 192.0.2.7\r\n"))
        // A deletion names exactly the version that was valid last, and holds only this one line.
        let gone = own().packet(deletion: true)
        #expect(gone[0] == 0x24 && hash(gone) == hash(own().packet(deletion: false)))
        #expect(Array(gone[8...]) == Array(("application/sdp\0" + line).utf8))
    }

    /// SPEC section 4: a talker must not name a clock it does not follow.
    @Test func saysOnlyWhatIsTrue() {
        let clock = "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0"
        let free = own().sdp
        let following = own(clock: clock).sdp
        #expect(free.contains("a=ts-refclk:private\r\na=mediaclk:sender\r\n") && !free.contains("direct"))
        #expect(following.contains("a=ts-refclk:\(clock)\r\na=mediaclk:direct=0\r\n"))
        #expect(!following.contains("sender"))
        let read = readAnnouncement(own(clock: "ptp=x").packet(deletion: false))
        #expect(read?.streams.first?.clock == "ptp=x")
        for line in [
            "m=audio 5004 RTP/AVP 98", "a=rtpmap:98 L24/48000/2", "a=ptime:1", "c=IN IP4 239.69.7.250/1", "t=0 0",
        ] {
            #expect(free.contains(line + "\r\n"))
        }
    }

    @Test func aNameStaysOneLine() {
        func lines(_ sdp: String) -> Int { sdp.components(separatedBy: "\r\n").count }
        let evil = own("Mix\r\nm=audio 9 RTP/AVP 0\r\na=tool:x")
        #expect(lines(evil.sdp) == lines(own().sdp))
        #expect(readAnnouncement(evil.packet(deletion: false))?.streams.count == 1)
        #expect(own(" \n ").name == "Tonewire")
        #expect(own(String(repeating: "ü", count: 500)).name.count == 64)
    }
}
