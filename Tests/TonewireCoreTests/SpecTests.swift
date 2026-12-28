// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// One test per rule of the SPEC that the other tests do not cover. "Case" is the number in the
/// test list of the SPEC.
@Suite struct SpecTests {
    // MARK: Section 2, audio

    @Test("Section 2: payload types from 96 to 127, and no others")
    func payloadTypes() {
        for type in 0...127 as ClosedRange<UInt8> {
            let bytes: [UInt8] = [0x80, type, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 7, 7, 7]
            #expect((bytes.withUnsafeBytes { RTPPacket($0) } != nil) == (type >= 96), "\(type)")
        }
    }

    @Test("Section 2: L24 and L16 with 1 to 8 channels at 48 kHz")
    func commonFormats() {
        for format in ["L24", "L16"] {
            for channels in 1...8 {
                let sdp = Sample.sdp.with("L24/48000/2", "\(format)/48000/\(channels)")
                let stream = readAnnouncement(Sample.sap(sdp))?.streams.first
                #expect(stream?.channels == channels && stream?.rate == 48_000, "\(format) \(channels)")
                #expect(stream?.format.name == format && stream?.offeredFormats == 1)
            }
        }
    }

    @Test("Section 2: a listener can tell whether a description offers exactly one format")
    func exactlyOneFormat() {
        func offered(_ types: String, _ lines: String...) -> Int? {
            let sdp = Sample.sdp.with("RTP/AVP 96", "RTP/AVP " + types)
                .with("a=ptime:1\r\n", lines.map { "a=rtpmap:\($0)\r\n" }.joined())
            return readAnnouncement(Sample.sap(sdp))?.streams.first?.offeredFormats
        }
        #expect(offered("96") == 1 && offered("96", "97 L16/48000/2") == 1)
        #expect(offered("96 97", "97 L16/48000/2") == 2 && offered("97 96 98", "97 L16/48000/2") == 3)
        // One without a name, or one that has a fixed meaning, is a second format too.
        #expect(offered("96 97") == 2 && offered("10 96") == 2)
        // The same one twice is still one. But whoever explains it in two ways offers two.
        #expect(offered("96 96") == 1 && offered("96", "96 L24/48000/2") == 1)
        #expect(offered("96", "96 L16/48000/3") == 2)
    }

    // MARK: Section 3, addresses

    @Test("Section 3: a talker never sends audio to 239.255.0.0/16")
    func announcementRangeIsNotForAudio() {
        let start = address("239.255.0.0")
        #expect((0...0xFFFF).allSatisfy { !SendTarget.isAllowed(start | $0, reserved: nil) })
    }

    @Test("Section 3: a listener accepts any valid multicast address")
    func anyMulticastAddress() {
        for group in ["224.0.1.1", "232.1.2.3", "239.0.0.1", "239.255.0.1", "239.255.255.254"] {
            let bytes = Sample.sap(Sample.sdp.with("239.69.10.1", group))
            #expect(readAnnouncement(bytes)?.streams.first?.group == group)
        }
        #expect(!IPv4.isMulticast("223.255.255.255") && !IPv4.isMulticast("240.0.0.0"))
    }

    @Test("An address is four plain numbers from 0 to 255")
    func plainAddresses() {
        #expect(IPv4.number("192.0.2.1") == 0xC000_0201 && IPv4.number("0.0.0.0") == 0)
        for last in ["", ".", ".1.1", ".256", ".01", ".+1", ".x", ".-1"] {
            let bad = "192.0.2" + last
            #expect(IPv4.number(bad) == nil, "\(bad)")
        }
    }

    // MARK: Section 4, finding streams

    /// Writes exactly the example in the SPEC, if the hardware address is the one given there.
    private func own(
        _ port: MACAddress? = nil, id: UInt64 = 2_469_135_780, version: UInt64 = 3_999_000_001
    ) -> OwnAnnouncement {
        OwnAnnouncement(
            id: id, name: "Monitor mix",
            target: SendTarget(group: address("239.69.10.1"), port: 5004, reserved: nil)!,
            source: address("192.0.2.10"), format: .l24, channels: 2, clock: .free(port: port), version: version)!
    }

    @Test("Section 4: our own payload type field ends with exactly one zero byte")
    func strictPayloadTypeField() {
        let bytes = own().packet(deletion: false)
        #expect(bytes[0] == 0x20 && bytes[1] == 0 && Array(bytes[4..<8]) == [192, 0, 2, 10])
        #expect(Array(bytes[8...]) == Array(("application/sdp\0" + own().sdp).utf8))
        #expect(own().sdp.hasPrefix("v=0\r\n") && own().sdp.hasSuffix("\r\n"))
    }

    /// After 32768 versions the numbers start again. Two ids, because only for one of them the
    /// calculation would reach zero by itself.
    @Test("Section 4: the hash is never zero and differs for every version")
    func hashOverAllVersions() {
        for id in [2, 1] as [UInt64] {
            var hashes: Set<Int> = []
            for version in 0..<32_768 as Range<UInt64> {
                let bytes = own(id: id, version: version).packet(deletion: true)
                hashes.insert(Int(bytes[2]) << 8 | Int(bytes[3]))
            }
            #expect(hashes.count == 32_768 && !hashes.contains(0))
        }
    }

    @Test("Section 4, case 1: all five forms of the payload type field, with both line endings")
    func tolerantPayloadTypeField() {
        // The samples must really differ, or half of this test checks nothing.
        #expect(Sample.sdp.utf8.contains(13) && !Sample.sdpWithLF.utf8.contains(13))
        for type in ["application/sdp\0", "application/sdp\r\n", "application/sdp\n", "application/sdp", ""] {
            for sdp in [Sample.sdp, Sample.sdpWithLF] {
                #expect(readAnnouncement(Sample.sap(sdp, type: type))?.streams == [Sample.stream])
            }
        }
    }

    @Test("Section 4, case 3: source and hash together tell announcements apart")
    func sameHashFromTwoSources() throws {
        var list = AnnouncementList()
        for (hash, source) in [(1, 1), (1, 2), (2, 2)] as [(UInt8, UInt8)] {
            let sdp = Sample.sdp.with("239.69.10.1", "239.69.\(source).\(hash)")
            list.take(try #require(readAnnouncement(Sample.sap(sdp, hash: hash, source: source))), at: 0)
        }
        #expect(list.list(at: 1).map(\.stream.group) == ["239.69.1.1", "239.69.2.1", "239.69.2.2"])
    }

    @Test("Section 4: missing lines and any clock offset are no reason to reject")
    func missingLinesAndOffsets() {
        let full = Sample.sdp + "a=ts-refclk:ptp=x\r\na=mediaclk:direct=0\r\n"
        for missing in ["a=ptime:1\r\n", "a=ts-refclk:ptp=x\r\n", "a=mediaclk:direct=0\r\n", "a=recvonly\r\n"] {
            #expect(readAnnouncement(Sample.sap(full.with(missing, "")))?.streams.count == 1, "\(missing)")
        }
        for offset in ["0", "1", "4294967295", "963214424"] {
            let sdp = full.with("direct=0", "direct=\(offset)")
            #expect(readAnnouncement(Sample.sap(sdp))?.streams.count == 1, "\(offset)")
        }
    }

    @Test("Section 4: the example in the SPEC can be read, and we write exactly the same")
    func exampleFromTheSpec() {
        let sdp = [
            "v=0", "o=- 1234567890 3999000001 IN IP4 192.0.2.10", "s=Monitor mix", "c=IN IP4 239.69.10.1/1",
            "t=0 0", "m=audio 5004 RTP/AVP 98", "a=rtpmap:98 L24/48000/2", "a=ptime:1",
            "a=ts-refclk:localmac=00-00-5E-00-53-01", "a=mediaclk:sender", "a=recvonly", "",
        ].joined(separator: "\r\n")
        let stream = readAnnouncement(Sample.sap(sdp))?.streams.first
        #expect(stream?.name == "Monitor mix" && stream?.group == "239.69.10.1" && stream?.payloadType == 98)
        #expect(own(MACAddress([0, 0, 0x5E, 0, 0x53, 1])).sdp == sdp)
    }

    /// The damaged ones come from another source. A damaged copy from the same source can look
    /// like a deletion, and nothing in SAP can tell the two apart.
    @Test("Section 4, case 6: 3000 damaged announcements do not push out a valid stream")
    func damagedAnnouncements() throws {
        var list = AnnouncementList()
        list.take(try #require(readAnnouncement(Sample.sap(Sample.sdp))), at: 0)
        var random = SeededRandom(6)
        let other = Sample.sap(Sample.sdp.with("239.69.10.1", "239.69.20.1"), source: 9)
        var understood = 0
        for _ in 0..<3000 {
            var bytes = other
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                // Everything but the source.
                let position = Int.random(in: 0..<bytes.count, using: &random)
                if !(4..<8).contains(position) { bytes[position] = UInt8.random(in: 0...255, using: &random) }
            }
            if let damaged = readAnnouncement(bytes) {
                understood += 1
                list.take(damaged, at: 1)
            }
        }
        // Otherwise this test would prove nothing.
        #expect(understood > 100)
        #expect(list.list(at: 2).contains { $0.stream == Sample.stream })
    }

    @Test("Section 4, case 4: a stream announced only every 5 minutes stays in the list")
    func rareAnnouncements() throws {
        let announcement = try #require(readAnnouncement(Sample.sap(Sample.sdp)))
        var list = AnnouncementList()
        func entry(seenRecently: Bool) -> AnnouncementList.Entry {
            .init(
                stream: Sample.stream, source: address("192.0.2.1"), seenRecently: seenRecently,
                identity: Announcement.Identity(session: 1, origin: "192.0.2.1"))
        }
        for round in 0..<20 as Range<Int64> {
            let time = round * 300 * FrameTime.second
            list.take(announcement, at: time)
            #expect(list.list(at: time + 59 * FrameTime.second) == [entry(seenRecently: true)])
            for later in [60, 299] as [Int64] {
                let entries = list.list(at: time + later * FrameTime.second)
                #expect(entries == [entry(seenRecently: false)])
            }
        }
    }

    @Test("Section 4: a free-running talker names its clock as localmac or local")
    func freeRunningClock() {
        let port = MACAddress([0, 0, 0x5E, 0, 0x53, 1])
        #expect(own(port).sdp.contains("\r\na=ts-refclk:localmac=00-00-5E-00-53-01\r\n"))
        #expect(own(nil).sdp.contains("\r\na=ts-refclk:local\r\n"))
    }
}
