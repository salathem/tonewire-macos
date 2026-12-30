// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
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
        for _ in 0..<20_000 { all.insert(SendTarget.suggestion(reserved: reserved, using: &random) ?? 0) }
        #expect(all.allSatisfy { group in
            SendTarget.isAllowed(group, reserved: reserved) && group >> 16 == address("239.69.0.0") >> 16
                && (1...254).contains(group & 255)
        })
        #expect(all.count > 15_000)
        #expect(IPv4.text(address("239.69.7.250")) == "239.69.7.250")
    }

    /// SPEC section 3: the range must be configurable.
    @Test func suggestsFromTheRangeOfTheUser() {
        var random = SeededRandom(2)
        func suggest(_ first: String, _ last: String) -> UInt32? {
            SendTarget.suggestion(in: address(first)...address(last), reserved: reserved, using: &random)
        }
        #expect(suggest("239.1.2.3", "239.1.2.3") == address("239.1.2.3"))
        for _ in 0..<1000 {
            // Half of it belongs to another device, or to the announcements.
            #expect(suggest("239.100.0.0", "239.101.255.255").map { $0 >> 16 } == address("239.101.0.0") >> 16)
            #expect(suggest("239.254.0.0", "239.255.255.255").map { $0 >> 16 } == address("239.254.0.0") >> 16)
        }
        // Nothing in there is allowed.
        for (first, last) in [
            ("239.100.0.0", "239.100.255.255"), ("239.255.0.0", "239.255.255.255"), ("192.0.2.0", "192.0.2.255"),
            ("239.1.2.255", "239.1.3.0"),
        ] {
            #expect(suggest(first, last) == nil, "\(first)")
        }
    }

    private func own(
        _ name: String = "In-ear café", clock: OwnClock = .free(port: nil), id: UInt64 = 42,
        version: UInt64 = 3_976_000_000, format: SampleFormat = .l24, channels: Int = 2, timeToLive: UInt8 = 1
    ) -> OwnAnnouncement {
        let target = SendTarget(
            group: address("239.69.7.250"), port: 5004, reserved: reserved, timeToLive: timeToLive)!
        return OwnAnnouncement(
            id: id, name: name, target: target, source: address("192.0.2.7"), format: format, channels: channels,
            clock: clock, version: version)!
    }

    @Test func ourAnnouncementCanBeRead() throws {
        let here = try #require(readAnnouncement(own().packet(deletion: false)))
        let gone = try #require(readAnnouncement(own().packet(deletion: true)))
        #expect(here.streams == [
            .init(name: "In-ear café", group: "239.69.7.250", port: 5004, channels: 2, rate: 48_000, format: .l24,
                  payloadType: OwnAnnouncement.payloadType),
        ])
        #expect(gone.isDeletion && gone.id == here.id && here.source == address("192.0.2.7"))
        // The same id always gives the same numbers, another id gives others.
        #expect(own().packet(deletion: false) == own().packet(deletion: false))
        #expect(readAnnouncement(own(id: 43).packet(deletion: false))?.id != here.id)
        #expect(OwnAnnouncement.ssrcBase(for: 42) == OwnAnnouncement.ssrcBase(for: 42))
        #expect(OwnAnnouncement.ssrcBase(for: 42) != OwnAnnouncement.ssrcBase(for: 43))
        #expect(OwnAnnouncement.ssrcBase(for: 42) & 0xFF == 0)
    }

    /// SPEC section 2: L24 or L16 with 1 to 8 channels.
    @Test func announcesOnlyFormatsWeMaySend() throws {
        for format in [.l24, .l16] as [SampleFormat] {
            for channels in 1...8 {
                let one = own(format: format, channels: channels)
                #expect(one.sdp.contains("\r\na=rtpmap:98 \(format.name)/48000/\(channels)\r\n"))
                let read = readAnnouncement(one.packet(deletion: false))?.streams.first
                #expect(read?.format == format && read?.channels == channels && read?.offeredFormats == 1)
            }
        }
        func make(_ target: SendTarget, _ format: SampleFormat, _ channels: Int) -> OwnAnnouncement? {
            OwnAnnouncement(
                id: 1, name: "", target: target, source: address("192.0.2.7"), format: format, channels: channels,
                clock: .free(port: nil), version: 1)
        }
        let good = try #require(target("239.69.1.2"))
        #expect(make(good, .l24, 1) != nil && make(good, .l24, 0) == nil && make(good, .l16, 9) == nil)
        #expect(make(good, .other("L20"), 2) == nil && make(good, .other("L24"), 2) == nil)
        // Audio never goes where the announcements are.
        #expect(make(SendTarget(), .l24, 2) == nil)
    }

    /// SPEC section 3: the TTL can be changed, and the description says what the socket does.
    @Test func theTimeToLiveIsInTheDescription() throws {
        for timeToLive in 1...255 as ClosedRange<UInt8> {
            let one = own(timeToLive: timeToLive)
            #expect(one.target.timeToLive == timeToLive)
            #expect(one.sdp.contains("\r\nc=IN IP4 239.69.7.250/\(timeToLive)\r\n"))
        }
        #expect(target("239.69.1.2")?.timeToLive == 1 && SendTarget().timeToLive == 255)
        #expect(SendTarget(group: address("239.69.1.2"), port: 5004, reserved: nil, timeToLive: 0) == nil)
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
        let next = own("Another", version: 3_976_000_001).sdp
        #expect(next.contains("o=- 21 3976000001 IN IP4 192.0.2.7\r\n"))
        // A deletion names exactly the version that was valid last, and holds only this one line.
        let gone = own().packet(deletion: true)
        #expect(gone[0] == 0x24 && hash(gone) == hash(own().packet(deletion: false)))
        #expect(Array(gone[8...]) == Array(("application/sdp\0" + line).utf8))
    }

    /// Every ten seconds, plus or minus a random tenth, also in a network with many streams: a console lets go of
    /// a stream that is announced too seldom. Only with very many all together stay near 40,000 bit/s.
    @Test func announcesLessOftenIfThereAreMany() {
        var random = SeededRandom(3)
        for (count, seconds) in [(0, 10), (1, 10), (17, 10), (45, 10), (166, 10), (200, 12), (256, 15.36)] {
            let all = (0..<2000).map { _ in
                Double(OwnAnnouncement.pause(announcements: count, bytes: 300, using: &random)) / 1e9
            }
            #expect(all.min()! >= seconds * 0.8999 && all.max()! <= seconds * 1.1001)
            // It uses the whole range, so that not everybody announces at the same time.
            #expect(all.min()! < seconds * 0.905 && all.max()! > seconds * 1.095)
            let bits = Double(count * 300 * 8) / (all.reduce(0, +) / 2000)
            #expect(bits < 41_000 && (count < 167 || bits > 39_000), "\(count): \(bits) bit/s")
        }
    }

    /// SPEC section 4: the source and the session number say which stream it is. The hash does not, because it
    /// changes with every description.
    @Test func theSessionNumberCanBeRead() {
        for id in [0, 42, .max] as [UInt64] {
            let read = readAnnouncement(own(id: id).packet(deletion: false))
            #expect(read?.session == OwnAnnouncement.session(for: id) && read?.session == id >> 1)
        }
        #expect(readAnnouncement(own().packet(deletion: true))?.session == nil)
        #expect(readAnnouncement(Sample.sap(Sample.sdp))?.session == 1)
        for bad in [
            "o=- x 0 IN IP4 192.0.2.1", "o=-", "o=", "x=- 1 0 IN IP4 192.0.2.1", "o=- -1 0 IN IP4 192.0.2.1",
        ] {
            let read = readAnnouncement(Sample.sap(Sample.sdp.with("o=- 1 0 IN IP4 192.0.2.1", bad)))
            #expect(read != nil && read?.session == nil && read?.streams == [Sample.stream], "\(bad)")
        }
        // Only the one at the top counts.
        #expect(readAnnouncement(Sample.sap(Sample.sdp + "o=- 9 0 IN IP4 192.0.2.1\r\n"))?.session == 1)
    }

    private let clockName = "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0"

    /// SPEC section 4: a talker must not name a clock it does not follow.
    @Test func saysOnlyWhatIsTrue() throws {
        let port = try #require(MACAddress([0, 0, 0x5E, 0, 0x53, 1]))
        let free = own(clock: .free(port: port)).sdp
        let unnamed = own().sdp
        let following = own(clock: .following(try #require(PTPClock(announced: clockName)))).sdp
        #expect(free.contains("a=ts-refclk:localmac=00-00-5E-00-53-01\r\na=mediaclk:sender\r\n"))
        #expect(unnamed.contains("a=ts-refclk:local\r\na=mediaclk:sender\r\n"))
        #expect(following.contains("a=ts-refclk:\(clockName)\r\na=mediaclk:direct=0\r\n"))
        #expect(!free.contains("direct") && !free.contains("ptp") && !unnamed.contains("ptp"))
        #expect(!following.contains("sender") && !following.contains("local"))
        #expect([free, unnamed, following].allSatisfy { !$0.contains("private") })
        // Only a network clock is one that others can follow too.
        #expect(readAnnouncement(Sample.sap(free))?.streams.first?.clock == nil)
        #expect(readAnnouncement(Sample.sap(following))?.streams.first?.clock == clockName)
        for line in [
            "m=audio 5004 RTP/AVP 98", "a=rtpmap:98 L24/48000/2", "a=ptime:1", "c=IN IP4 239.69.7.250/1", "t=0 0",
        ] {
            #expect(free.contains(line + "\r\n"))
        }
    }

    /// Half a name, or one that was cut off, could stand for another clock.
    @Test func onlyFullClockNames() {
        #expect(PTPClock(announced: clockName)?.name == clockName)
        #expect(PTPClock(announced: "ptp=IEEE1588-2008:00-00-5e-00-53-01-00-00:127") != nil)
        for bad in [
            "", "ptp=", "ptp=x", "ptp=IEEE1588-2008", "ptp=IEEE1588-2008:traceable", "localmac=00-00-5E-00-53-01",
            "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:",
            "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:128", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:+1",
            "ptp=IEEE1588-2008:00-00-5E-00-53-01-00:0", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-0:0",
            "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00-+1:0", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-xx:0",
            "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0:0", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0 ",
            "ptp=IEEE1588-2002:00-00-5E-00-53-01-00-00:0", "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00-xx:0",
        ] {
            #expect(PTPClock(announced: bad) == nil, "\(bad)")
        }
    }

    @Test func onlyRealHardwareAddresses() {
        #expect(MACAddress([0, 0, 0x5E, 0, 0x53, 0xAF])?.text == "00-00-5E-00-53-AF")
        // The loopback interface, everybody, a group, and too few or too many bytes.
        for bad in [
            [0, 0, 0, 0, 0, 0], [255, 255, 255, 255, 255, 255], [1, 0, 0x5E, 1, 2, 3], [0, 0, 0x5E, 0, 0x53],
            [0, 0, 0x5E, 0, 0x53, 1, 0], [],
        ] as [[UInt8]] {
            #expect(MACAddress(bad) == nil, "\(bad)")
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
