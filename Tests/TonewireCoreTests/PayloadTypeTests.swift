// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Some talkers announce one payload type and send another (SPEC section 2, case 8 in the test list). They may
/// be heard only if everything else is certain.
@Suite struct PayloadTypeTests {
    private static let ours = address("192.0.2.1")

    private func announced(
        _ payloadType: UInt8, _ format: SampleFormat = .l24, channels: Int = 2, formats: Int = 1,
        by source: UInt32 = ours
    ) -> ExpectedStream {
        let stream = Announcement.Stream(
            name: "Mix", group: "239.69.10.1", port: 5004, channels: channels, rate: 48_000, format: format,
            payloadType: payloadType, offeredFormats: formats)
        return ExpectedStream(stream, announcedBy: source)!
    }

    @Test("Section 2, case 8: it plays if everything else fits, with a fade, and it says so",
          arguments: [(24, 2), (16, 2), (16, 3)])
    func plays(bits: Int, channels: Int) {
        let talker = TestTalker(channels: channels, payloadType: 99, bits: bits)
        let bench = ReceiverBench(
            talker, expecting: announced(96, bits == 16 ? .l16 : .l24, channels: channels), record: [0])
        bench.run(1.5)
        #expect(bench.status() == StreamStatus(state: .playing, unannouncedPayloadType: 99))
        #expect(bench.sound(0).max()! > 0.49 && largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        // With the announced one there is nothing to say.
        let normal = ReceiverBench(
            talker, expecting: announced(99, bits == 16 ? .l16 : .l24, channels: channels))
        normal.run(1.5)
        #expect(normal.status() == StreamStatus(state: .playing))
    }

    @Test("Section 2, case 8: otherwise it stays silent, and it says so") func staysSilent() {
        let talker = TestTalker(channels: 2, payloadType: 99)
        // Two formats are offered, or it comes from another address.
        for expected in [announced(96, formats: 2), announced(96, by: address("192.0.2.7"))] {
            let bench = ReceiverBench(talker, expecting: expected)
            bench.run(3)
            // Two channels with three bytes each.
            #expect(bench.status() == StreamStatus(state: .otherPayloadType(99), bytesPerFrame: 6))
            #expect(bench.blocks.isEmpty)
            #expect(bench.receiver.talker(in: 0) == nil)
            // The talker is corrected: it plays by itself, and nobody has to fear anything any more.
            bench.talkers[0]!.payloadType = 96
            bench.run(0.5)
            #expect(bench.state() == .searching)
            bench.run(1)
            #expect(bench.status() == StreamStatus(state: .playing) && bench.blocks.count > 300)
        }
        // With the announced payload type neither of these matters.
        for expected in [announced(99, formats: 2), announced(99, by: address("192.0.2.7"))] {
            let bench = ReceiverBench(talker, expecting: expected)
            bench.run(1.5)
            #expect(bench.status() == StreamStatus(state: .playing))
        }
    }

    /// Everything about the address fits, but the packets are something else.
    @Test("Section 2, case 8: another format under another payload type is never heard", arguments: [
        (TestTalker(channels: 3, bits: 16), SampleFormat.l24, 2, StreamState.unreadable),
        (TestTalker(channels: 2), .l16, 3, .unreadable),
        (TestTalker(channels: 2, bits: 16), .l24, 2, .unreadable),
        (TestTalker(channels: 1), .l24, 2, .otherChannels(1)),
        (TestTalker(channels: 8, frames: 12), .l24, 2, .otherChannels(8)),
        (TestTalker(channels: 2, frames: 96, rate: 96_000), .l24, 2, .otherRate(96_000)),
    ])
    func anotherFormat(_ talker: TestTalker, _ format: SampleFormat, _ channels: Int, _ state: StreamState) {
        let bench = ReceiverBench(talker, expecting: announced(96, format, channels: channels))
        bench.run(4)
        #expect(bench.state() == state && bench.blocksWithSound == 0, "\(bench.state())")
    }

    /// Every packet must come from the right address, not only the first one.
    @Test func packetsFromAnotherAddressDoNotCount() {
        let bench = ReceiverBench(TestTalker(channels: 2, ssrc: 5), expecting: announced(96), record: [0])
        bench.run(1.5)
        bench.forget()
        // Someone else pretends to be this talker and is always a little earlier.
        bench.talkers[100] = bench.talkers[0]!.with {
            $0.source = address("192.0.2.66")
            $0.sound = { _, _ in 8_000_000 }
            $0.delay = { _, _ in 0.1 }
        }
        bench.run(0.5)
        #expect(bench.status() == StreamStatus(state: .playing, unannouncedPayloadType: 99))
        #expect(largestStep(bench.sound(0)) <= undisturbedStep(440, level: 0.5) && bench.loudest > 0.49)
        // When the real one is gone, the other one does not take its place.
        bench.talkers[0]!.isOn = false
        bench.run(3)
        #expect(bench.state() == .gone)
        #expect(bench.loudest < 0.51)
    }

    /// A talker with the wrong payload type must not keep the right one away. The check would otherwise
    /// go on forever.
    @Test func theRightOneIsFoundNextToAWrongOne() {
        let wrong = TestTalker(channels: 2, payloadType: 99, ssrc: 1).with { $0.delay = { _, _ in 0.1 } }
        let bench = ReceiverBench(
            [0: wrong, 100: wrong.with { ($0.payloadType, $0.ssrc) = (96, 2) }],
            expecting: [0: announced(96, formats: 2)])
        bench.run(1.5)
        #expect(bench.status() == StreamStatus(state: .playing) && bench.receiver.talker(in: 0)! == (2, 96))
    }

    // MARK: How long it takes

    @Test("Section 2: at least 100 matching packets in a row, and at least a second", arguments: [
        // Frames per packet, so many packets a second, and when it has seen enough.
        (48, 1.001), (480, 1.01), (720, 1.515), (960, 2.02),
    ])
    func howLongItIsChecked(frames: Int, enough: Double) {
        for payloadType in [96, 99] as [UInt8] {
            let talker = TestTalker(channels: 1, frames: frames, payloadType: payloadType)
            let bench = ReceiverBench(talker, expecting: announced(96, channels: 1))
            bench.run(enough - 0.0009)
            #expect(bench.state() == .searching && bench.blocks.isEmpty)
            bench.run(0.0021 + Double(frames) / 48_000)
            #expect(bench.state() == .playing && bench.receiver.talker(in: 0) != nil)
        }
    }

    /// One packet with another length in between, and it counts from the start again.
    @Test func inARowMeansInARow() {
        let bench = ReceiverBench(TestTalker(channels: 2, frames: 480), expecting: announced(96))
        bench.run(0.6)
        let talker = bench.talkers[0]!
        bench.deliver(talker.with { $0.channels = 1 }.bytes(talker.frame - 480, talker.sequenceNumber &- 1))
        bench.run(0.9)
        #expect(bench.state() == .searching)
        bench.run(0.3)
        #expect(bench.state() == .playing)
    }

    // MARK: What is announced

    @Test("Section 2: the announced payload type is the one that belongs to the format")
    func readsThePayloadType() {
        func stream(_ types: String, _ lines: String...) -> Announcement.Stream? {
            let sdp = Sample.sdp.with("RTP/AVP 96", "RTP/AVP " + types)
                .with("a=ptime:1\r\n", lines.map { "a=rtpmap:\($0)\r\n" }.joined())
            return readAnnouncement(Sample.sap(sdp))?.streams.first
        }
        #expect(stream("96")?.payloadType == 96 && stream("97", "97 L16/48000/2")?.payloadType == 97)
        // The first one that has a name.
        #expect(stream("98 97 96", "97 L16/48000/2")?.payloadType == 97)
        #expect(stream("127", "127 L24/48000/2")?.payloadType == 127)
        // A packet has seven bits for it.
        for word in ["128", "300", "x", "-1"] { #expect(stream(word, "\(word) L24/48000/2") == nil, "\(word)") }
    }

    @Test("Section 4: the list says who announced a stream, and what can be played from it")
    func fromTheListToTheReceiver() throws {
        var list = AnnouncementList()
        list.take(try #require(readAnnouncement(Sample.sap(Sample.sdp, source: 7))), at: 0)
        let entry = try #require(list.list(at: 1).first)
        #expect(entry.source == address("192.0.2.7"))
        let expected = try #require(ExpectedStream(entry.stream, announcedBy: entry.source))
        #expect(expected.format == .l24 && expected.channels == 2)
        #expect(expected.allows(96, from: 1) && !expected.allows(97, from: 1) && !expected.isUnannounced(96))
        #expect(expected.allows(97, from: address("192.0.2.7")) && expected.isUnannounced(97))
    }

    @Test("Section 4: by hand, L24 and L16 with 1 to 8 channels") func byHand() {
        for format in [.l24, .l16] as [SampleFormat] {
            for channels in 1...8 {
                let expected = ExpectedStream(format: format, channels: channels)
                #expect(expected?.format == format && expected?.channels == channels)
                // Nobody has announced a payload type, so none is wrong.
                #expect(expected?.allows(96, from: 0) == true && expected?.isUnannounced(127) == false)
            }
            #expect(ExpectedStream(format: format, channels: 0) == nil)
            #expect(ExpectedStream(format: format, channels: 9) == nil)
        }
        #expect(ExpectedStream(format: .other("AM824"), channels: 2) == nil)
        let fast = Announcement.Stream(
            name: "", group: "239.69.10.1", port: 5004, channels: 2, rate: 96_000, format: .l24, payloadType: 96)
        #expect(ExpectedStream(fast, announcedBy: 1) == nil)
    }
}
