// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Reading what others announce.
@Suite struct AnnouncementTests {
    private func stream(_ old: String, _ new: String) -> Announcement.Stream? {
        readAnnouncement(Sample.sap(Sample.sdp.with(old, new)))?.streams.first
    }

    @Test func readsACommonAnnouncement() throws {
        let a = try #require(readAnnouncement(Sample.sap(Sample.sdp)))
        #expect(a.streams == [Sample.stream] && !a.isDeletion)
        // Without the field that says what it is.
        #expect(readAnnouncement(Sample.sap(Sample.sdp, type: ""))?.streams == [Sample.stream])
        // With authentication data.
        var signed = Sample.sap(Sample.sdp)
        signed[1] = 2
        signed.insert(contentsOf: Array(repeating: 9, count: 8), at: 8)
        #expect(readAnnouncement(signed)?.streams == [Sample.stream])
        #expect(readAnnouncement(signed)?.id == a.id)
        // Lines ending in LF only, as many write them.
        #expect(readAnnouncement(Sample.sap(Sample.sdpWithLF))?.streams == [Sample.stream])
    }

    /// One driver was measured writing it like this: a line break instead of the zero byte, always
    /// the same hash, and the address of the announcements as its own (SPEC section 4). No audio
    /// ever comes from there, so it is not listed. A real stream in the same form is.
    @Test func readsTheFormOfAFaultyDriver() throws {
        let clock = "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0"
        let driver = [
            "v=0", "o=Mac 1 1 IN IP4 192.0.2.1", "s=Mac (AES67)", "c=IN IP4 239.255.255.255/32", "t=0 0",
            "m=audio 5004 RTP/AVP 98", "a=rtpmap:98 L24/48000/8", "a=ts-refclk:\(clock)", "a=tool:example", "",
        ].joined(separator: "\r\n")
        func with(_ separator: String, _ sdp: String) -> Announcement? {
            let header: [UInt8] = [0x20, 0, 0x12, 0x34, 192, 0, 2, 1]
            return readAnnouncement(header + Array(("application/sdp" + separator + sdp).utf8))
        }
        let a = try #require(with("\r\n", driver))
        #expect(a.streams.isEmpty && !a.isDeletion && a.source == address("192.0.2.1"))
        let real = try #require(with("\r\n", driver.with("239.255.255.255", "239.69.10.1")))
        #expect(real.streams == [
            .init(name: "Mac (AES67)", group: "239.69.10.1", port: 5004, channels: 8, rate: 48_000, format: .l24,
                  payloadType: 98, clock: clock),
        ])
        for separator in ["\0", "\n", "\r\n", "\0\0", "\r\n\0", ""] {
            #expect(with(separator, Sample.sdp)?.streams == [Sample.stream])
        }
        // Anything else in between means: this is not SDP as we know it.
        for separator in [" ", ";v=1\r\n", "x"] { #expect(with(separator, Sample.sdp) == nil) }
        #expect(with("\r\n", "") == nil && with("", "") == nil)
    }

    @Test func reportsOtherFormatsAsTheyAre() {
        #expect(stream("L24/48000/2", "L24/96000/8")?.rate == 96_000)
        #expect(stream("L24/48000/2", "L16/48000/2")?.format == .l16)
        #expect(stream("L24/48000/2", "l24/48000/2")?.format == .l24)
        #expect(stream("L24/48000/2", "AM824/48000/2")?.format == .other("AM824"))
        let long = stream("L24/48000/2", String(repeating: "L24", count: 100) + "\u{202E}/48000/2")?.format
        #expect(long == .other(String(repeating: "L24", count: 21) + "L"))
        #expect([.l24, .l16, .other("x")].map(\SampleFormat.name) == ["L24", "L16", "x"])
        #expect(stream("L24/48000/2", "L24/48000")?.channels == 1)
        #expect(stream("s=Monitor mix", "s=")?.name == "239.69.10.1")
        // No audio, no multicast address, impossible numbers.
        let unusable = [
            ("m=audio", "m=video"), ("239.69.10.1", "192.0.2.7"), ("239.69.10.1", "239.69.10"),
            ("239.69.10.1", "239.69.10.256"), ("5004", "0"), ("5004", "70000"), ("48000/2", "48000/0"),
            ("48000/2", "48000/-3"), ("L24/48000/2", "L24"), ("rtpmap:96", "rtpmap:97"),
            ("IP4 239", "IP6 239"), ("RTP/AVP", "RTP/SAVP"),
        ]
        for (old, new) in unusable { #expect(stream(old, new) == nil, "\(new)") }
    }

    @Test func readsSeveralSectionsWithTheirOwnAddresses() {
        let two = Sample.sdp + [
            "m=video 6000 RTP/AVP 97", "a=rtpmap:97 raw/90000",
            "m=audio 5006/2 RTP/AVP 98 99", "c=IN IP4 239.69.1.1/32/2", "a=rtpmap:99 L24/48000/8", "",
        ].joined(separator: "\r\n")
        let second = Announcement.Stream(
            name: "Monitor mix", group: "239.69.1.1", port: 5006, channels: 8, rate: 48_000, format: .l24,
            payloadType: 99, offeredFormats: 2)
        #expect(readAnnouncement(Sample.sap(two))?.streams == [Sample.stream, second])
    }

    @Test func namesFromTheNetworkAreHarmless() throws {
        let long = String(repeating: "Ä", count: 5000)
        #expect(stream("Monitor mix", long)?.name == String(repeating: "Ä", count: 64))
        #expect(stream("Monitor mix", " Main\u{7}\t  mix\u{202E} ")?.name == "Main mix")
        // Not valid text: it stays readable.
        var bytes = Sample.sap(Sample.sdp)
        let position = try #require(bytes.firstRange(of: Array("Moni".utf8))).lowerBound
        bytes[position] = 0xFF
        #expect(readAnnouncement(bytes)?.streams.first?.name == "\u{FFFD}onitor mix")
        // The name of the clock comes from the network too.
        func clock(_ name: String) -> String? {
            stream("a=recvonly", "a=ts-refclk:ptp=" + name)?.clock
        }
        #expect(clock(long) == "ptp=" + String(repeating: "Ä", count: 60))
        #expect(clock("IEEE\u{7}1588\u{202E} ") == "ptp=IEEE 1588")
    }

    @Test func damagedOnesDoNotCrash() {
        #expect(readAnnouncement([]) == nil)
        #expect(readAnnouncement(Sample.sap("")) == nil)
        #expect(readAnnouncement(Sample.sap("nonsense")) == nil)
        #expect(readAnnouncement(Sample.sap(Sample.sdp, first: 0x40)) == nil)
        // IPv6, encrypted, compressed.
        for first in [0x30, 0x22, 0x21] as [UInt8] {
            #expect(readAnnouncement(Sample.sap(Sample.sdp, first: first)) == nil)
        }
        #expect(readAnnouncement([0x20, 255, 0, 1, 1, 2, 3, 4, 5]) == nil)
        var random = SeededRandom(12)
        let edge = EdgeMemory()
        let good = Sample.sap(Sample.sdp)
        for i in 0..<20_000 {
            let length = i % 2 == 0 ? Int.random(in: 0...good.count, using: &random) : good.count
            var bytes = Array(good.prefix(length))
            for _ in 0..<Int.random(in: 0...6, using: &random) where !bytes.isEmpty {
                let position = Int.random(in: 0..<bytes.count, using: &random)
                bytes[position] = UInt8.random(in: 0...255, using: &random)
            }
            for found in edge.with(bytes, { Announcement($0) })?.streams ?? [] {
                let isUsable = IPv4.isMulticast(found.group) && (1...64).contains(found.channels)
                if !isUsable || found.name.isEmpty { Issue.record("\(found)") }
            }
        }
    }

    /// SPEC section 4: after a minute it is only marked, and it is removed much later.
    @Test func theListForgets() throws {
        var list = AnnouncementList()
        let second = FrameTime.second
        func a(_ name: String, _ group: String, hash: UInt8, first: UInt8 = 0x20) throws -> Announcement {
            let sdp = Sample.sdp.with("Monitor mix", name).with("239.69.10.1", group)
            return try #require(readAnnouncement(Sample.sap(sdp, first: first, hash: hash)))
        }
        func recent(_ list: inout AnnouncementList, _ time: Int64) -> [String] {
            list.list(at: time).filter(\.seenRecently).map(\.stream.name)
        }
        list.take(try a("B", "239.69.0.2", hash: 2), at: 0)
        list.take(try a("A", "239.69.0.1", hash: 1), at: 30 * second)
        #expect(recent(&list, 59 * second) == ["A", "B"] && recent(&list, 61 * second) == ["A"])
        #expect(list.list(at: 61 * second).map(\.stream.name) == ["A", "B"])
        // The same hash with a new name, then another hash for the same address, then a deletion.
        list.take(try a("C", "239.69.0.1", hash: 1), at: 62 * second)
        #expect(recent(&list, 62 * second) == ["C"])
        list.take(try a("D", "239.69.0.1", hash: 9), at: 63 * second)
        #expect(recent(&list, 63 * second) == ["D"])
        list.take(try a("D", "239.69.0.1", hash: 9, first: 0x24), at: 64 * second)
        #expect(recent(&list, 64 * second) == ["C"])
        // A console may announce dozens of streams, also ones nobody needs. All of them are listed.
        var console = AnnouncementList()
        for i in 0..<33 {
            console.take(try a("Out \(i)", "239.69.1.\(i)", hash: UInt8(i)), at: Int64(i) * second / 3)
        }
        #expect(console.list(at: 12 * second).count == 33)
        // Flooded: the number stays limited.
        for i in 0..<1000 { list.take(numbered(i), at: 65 * second) }
        #expect(list.list(at: 65 * second).count == 256)
    }

    /// Every number has its own hash, address and port.
    private func numbered(_ i: Int, first: UInt8 = 0x20) -> Announcement {
        let (high, low) = (UInt8(i >> 8), UInt8(i & 255))
        let sdp = Sample.sdp.with("239.69.10.1", "239.70.\(high).\(low)").with("Monitor mix", "Number \(i)")
        return readAnnouncement([first, 0, high, low, 192, 0, 2, 5] + Array(sdp.utf8))!
    }

    /// SPEC section 4: after one hour, or after ten times the interval if that is longer.
    @Test func whenAStreamIsRemoved() {
        let minute = 60 * FrameTime.second
        /// How many minutes after the last announcement it is still listed.
        func kept(_ minutes: [Int64]) -> Int64 {
            var list = AnnouncementList()
            for time in minutes { list.take(numbered(1), at: time * minute) }
            return (0...).first { list.list(at: (minutes.last! + $0) * minute).isEmpty }!
        }
        #expect(kept([0]) == 60 && kept([0, 5]) == 60 && kept([0, 6]) == 60)
        #expect(kept([0, 7]) == 70 && kept([0, 20, 40, 60]) == 200)
        // One of them was lost, or each arrives twice, because it comes over two networks.
        #expect(kept([0, 10, 30]) == 200 && kept([0, 0, 10, 10, 20, 20]) == 100)
        // An outage of 50 minutes is soon forgotten.
        #expect(kept([0, 1, 51]) == 500 && kept([0, 1, 51, 52, 53, 54, 55]) == 60)
        // It had already been removed, and nobody looked: the time in between is not an interval.
        #expect(kept([0, 5, 500]) == 60)
    }

    /// Only a stream that was not seen recently makes room for a new one, and the oldest goes first.
    @Test func aFullListMakesRoom() {
        let second = FrameTime.second
        var list = AnnouncementList()
        for i in 0..<256 { list.take(numbered(i), at: Int64(i) * second / 10) }
        func names(_ time: Int64) -> Set<String> { Set(list.list(at: time).map(\.stream.name)) }
        list.take(numbered(500), at: 59 * second)
        #expect(names(59 * second).count == 256 && !names(59 * second).contains("Number 500"))
        // The first one is a minute old, but it was just announced again. So the second one goes.
        list.take(numbered(0), at: 59 * second)
        list.take(numbered(500), at: 61 * second)
        let now = names(61 * second)
        #expect(now.count == 256 && now.isSuperset(of: ["Number 0", "Number 2", "Number 500"]))
        #expect(!now.contains("Number 1"))
        // A known one is always welcome.
        list.take(numbered(200), at: 62 * second)
        #expect(list.list(at: 62 * second).contains { $0.stream.name == "Number 200" && $0.seenRecently })
        // Those that would be removed anyway go together, not one by one.
        let later = 2 * AnnouncementList.keptFor
        list.take(numbered(501), at: later)
        #expect(names(later) == ["Number 501"])
    }

    /// The talker renamed its stream and later ended it. The old name must not come back.
    @Test func anOldDescriptionDoesNotComeBack() throws {
        let minute = 60 * FrameTime.second
        var list = AnnouncementList()
        func a(_ name: String, hash: UInt8, first: UInt8 = 0x20) throws -> Announcement {
            let sdp = Sample.sdp.with("Monitor mix", name)
            return try #require(readAnnouncement(Sample.sap(sdp, first: first, hash: hash)))
        }
        list.take(numbered(7), at: 0)
        list.take(try a("Old", hash: 1), at: 0)
        for i in 1...30 as ClosedRange<Int64> { list.take(try a("New", hash: 2), at: i * minute) }
        #expect(list.list(at: 30 * minute).map(\.stream.name) == ["New", "Number 7"])
        list.take(try a("New", hash: 2, first: 0x24), at: 31 * minute)
        #expect(list.list(at: 31 * minute).map(\.stream.name) == ["Number 7"])
        // Deleting something unknown changes nothing.
        list.take(try a("New", hash: 2, first: 0x24), at: 32 * minute)
        #expect(list.list(at: 32 * minute).count == 1)
    }

    /// About 200 streams fit into a single announcement. Each would be a line in the window.
    @Test func manyStreamsInOneAnnouncementAreLimitedToo() throws {
        var list = AnnouncementList()
        for i in 0..<256 {
            let sections = (0..<200).map {
                "m=audio \(1024 + $0) RTP/AVP 96\r\na=rtpmap:96 L24/48000/2\r\n"
            }.joined()
            let sdp = "v=0\r\ns=Many\r\nc=IN IP4 239.69.1.\(i)\r\n" + sections
            let one = try #require(readAnnouncement(Sample.sap(sdp, hash: UInt8(i))))
            #expect(one.streams.count == 32 && one.streams.first?.port == 1024)
            list.take(one, at: 0)
        }
        #expect(list.list(at: 0).count == 256)
        // What was seen recently comes first, even if its name comes last.
        let late = Sample.sdp.with("Monitor mix", "Zebra")
        list.take(try #require(readAnnouncement(Sample.sap(late, hash: 1))), at: 100 * FrameTime.second)
        let entries = list.list(at: 100 * FrameTime.second)
        #expect(entries.count == 256 && entries.filter(\.seenRecently).map(\.stream.name) == ["Zebra"])
    }
}
