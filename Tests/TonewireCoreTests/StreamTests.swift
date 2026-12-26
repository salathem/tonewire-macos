// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
@testable import TonewireCore

/// From packets to sound, in artificial time. "Case" is the number in the test list of the SPEC.
@Suite struct StreamTests {
    private func frames(_ sound: [Float], channel: Int = 0) -> [Int64] {
        sound.map { frame(in: $0, channel: channel) }
    }

    // MARK: Whom it listens to

    @Test("Section 2: garbage is never heard")
    func garbageIsNeverHeard() {
        var random = SeededRandom(1)
        let bench = StreamBench(TestTalker().with { $0.isOn = false })
        let good = TestTalker().bytes(0, 0)
        for i in 0..<60_000 {
            var bytes: [UInt8]
            switch i % 3 {
            case 0:
                bytes = (0..<Int.random(in: 0...80, using: &random)).map { _ in
                    UInt8.random(in: 0...255, using: &random)
                }
            case 1:
                bytes = Array(good.prefix(Int.random(in: 0..<good.count, using: &random)))
            default:
                bytes = good
                for _ in 0..<4 {
                    bytes[Int.random(in: 0..<20, using: &random)] = UInt8.random(in: 0...255, using: &random)
                }
            }
            bench.deliver(bytes)
            if i % 10 == 0 { bench.run(0.001) }
        }
        #expect(bench.blocksWithSound == 0 && [.searching, .unreadable].contains(bench.state))
        // And in the middle of good sound: it goes on, and none of the garbage gets through.
        let middle = StreamBench(TestTalker(), record: [0])
        middle.run(1.5)
        middle.forget()
        let other = TestTalker(ssrc: 77, sound: { _, _ in 8_000_000 }).bytes(0, 0)
        for _ in 0..<500 {
            middle.deliver((0..<1164).map { _ in UInt8.random(in: 0...255, using: &random) })
            middle.deliver(other)
            middle.run(0.001)
        }
        let step = Float(0.5 * 2 * sin(.pi * 440 / 48_000)) * 1.001
        #expect(largestStep(middle.sound(0)) <= step && middle.state == .playing)
        #expect(middle.sound(0).max()! > 0.49)
    }

    @Test("Section 2: the payload type comes from the packet, and only one talker is heard at a time")
    func payloadTypeComesFromThePacket() {
        let bench = StreamBench(TestTalker(), record: [0])
        bench.run(1.2)
        #expect(bench.state == .playing && bench.stream.pointee.talker?.payloadType == 99)
        // Another one next to it does not count as long as the first one plays, even if everything
        // else is the same. Neither does another talker.
        let first = bench.talkers[0]
        for (payloadType, ssrc) in [(UInt8(96), first.ssrc), (99, 77)] {
            bench.talkers = [bench.talkers[0], bench.talkers[0].with {
                $0.payloadType = payloadType
                $0.ssrc = ssrc
                $0.sound = { _, _ in 8_000_000 }
                $0.delay = { _, _ in 0.1 }
            }]
            bench.run(0.1)
            bench.forget()
            bench.run(0.3)
            #expect(bench.sound(0).max()! < 0.51 && bench.sound(0).max()! > 0.49 && bench.status.lost == 0)
        }
        bench.talkers = [bench.talkers[0]]
        // It starts again and takes another one.
        bench.talkers[0].isOn = false
        bench.run(3)
        #expect(bench.state == .gone && bench.stream.pointee.isRunning(at: bench.now) == false)
        bench.talkers[0] = bench.talkers[0].with {
            ($0.isOn, $0.payloadType, $0.ssrc) = (true, 97, 5)
            ($0.firstTimestamp, $0.sequenceNumber) = (3_000_000_000, 40_000)
        }
        bench.run(1.2)
        #expect(bench.state == .playing && bench.status.lost == 0)
        #expect(bench.stream.pointee.talker?.payloadType == 97 && bench.stream.pointee.talker?.ssrc == 5)
    }

    /// A single wrong packet claims to be much further, and its sequence number and timestamp fit
    /// together. If it were believed, all real ones would count as overtaken for up to 33 seconds.
    @Test(arguments: [1000, 16_383, 32_766]) func aPacketFromTheFuture(packets: Int) {
        let bench = StreamBench(
            TestTalker(sequenceNumber: 60_000, firstTimestamp: 4_294_000_000), record: [0])
        func deliverWrongOne() {
            let talker = bench.talkers[0]
            let frame = talker.frame + Int64(packets * talker.frames)
            bench.deliver(talker.bytes(frame, talker.sequenceNumber &+ UInt16(packets)))
        }
        bench.run(0.5)
        deliverWrongOne()
        bench.run(0.02)
        deliverWrongOne()
        bench.run(1.2)
        #expect(bench.state == .playing)
        bench.forget()
        for _ in 0..<20 {
            deliverWrongOne()
            bench.run(0.05)
        }
        #expect(bench.status == StreamStatus(state: .playing))
        #expect(bench.sound(0).count == bench.blocksWithSound * 48 && bench.blocksWithSound > 990)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// One of these arrives exactly when the first second is over. It must not look like another rate.
    @Test func aPacketFromTheFutureIsNoOtherRate() throws {
        let talker = TestTalker(channels: 2)
        func packet(_ number: Int) -> [UInt8] { talker.bytes(Int64(number * 48), UInt16(number)) }
        func take(_ number: Int, at time: Int, by probe: inout StreamProbe) throws -> StreamProbe.Finding {
            try packet(number).withUnsafeBytes {
                probe.take(try #require(RTPPacket($0)), $0, Int64(time) * FrameTime.millisecond)
            }
        }
        var probe = try packet(0).withUnsafeBytes { StreamProbe(try #require(RTPPacket($0)), 0) }
        for i in 1..<1000 {
            let finding = try take(i, at: i, by: &probe)
            #expect(finding == .undecided)
        }
        var other = probe
        let honest = try take(1000, at: 1000, by: &probe)
        let wrong = try take(2000, at: 1000, by: &other)
        #expect(honest == .known(channels: 2, rate: 48_000) && wrong == .undecided)
    }

    // MARK: Every frame in its place

    @Test("Section 2, case 7: L24 with 1 to 8 channels, every channel in the right place", arguments: 1...8)
    func channelsInTheRightPlace(channels: Int) {
        let bench = StreamBench(TestTalker(channels: channels, sound: numbers), record: Array(0..<channels))
        bench.run(2.2)
        bench.forget()
        bench.run(0.5)
        let first = frames(bench.sound(0))
        #expect(isUnbroken(first) && first.count > 23_000)
        for channel in 1..<max(channels, 1) + 1 where channel < channels {
            #expect(frames(bench.sound(channel), channel: channel) == first, "\(channel)")
        }
        #expect(bench.status == StreamStatus(state: .playing))
    }

    /// AES67 allows more than 1 ms per packet, and less.
    @Test(arguments: [4, 6, 12, 16, 48, 192]) func otherPacketLengths(length: Int) {
        let bench = StreamBench(TestTalker(frames: length, firstTimestamp: 980, sound: numbers), record: [0, 7])
        bench.run(2.2)
        bench.forget()
        bench.run(0.5)
        let first = frames(bench.sound(0))
        #expect(isUnbroken(first) && first.count > 23_000)
        #expect(frames(bench.sound(7), channel: 7) == first && bench.status == StreamStatus(state: .playing))
    }

    @Test func countersWrapAround() {
        let talker = TestTalker(sequenceNumber: 64_036, firstTimestamp: .max - 110_000, sound: numbers)
        let bench = StreamBench(talker, record: [0])
        bench.run(2.2)
        bench.forget()
        bench.run(1)
        let heard = frames(bench.sound(0))
        #expect(isUnbroken(heard) && heard.count > 47_000)
        #expect(bench.status == StreamStatus(state: .playing))
    }

    // MARK: What is missing

    @Test("Section 5, case 10: lost and swapped packets do not click, and losses are counted")
    func lostAndSwappedPackets() {
        var random = SeededRandom(4)
        let lost = Set((0..<200).map { _ in Int.random(in: 1200..<21_000, using: &random) })
        let swapped = Set((0..<200).map { _ in Int.random(in: 1200..<21_000, using: &random) }).subtracting(lost)
        let talker = TestTalker().with {
            $0.delay = { packet, _ in lost.contains(packet) ? nil : swapped.contains(packet) ? 1.3 : 0.2 }
        }
        let bench = StreamBench(talker, record: [0, 7])
        bench.run(1.1)
        bench.forget()
        bench.run(20)
        #expect(bench.status == StreamStatus(state: .playing, lost: lost.count))
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect(largestStep(bench.sound(7)) <= allowedStep(720, level: 0.5))
        // This much is really missing: 1 ms, and then it fades in for 5 ms. It is never silent for longer.
        var (silence, longest) = (0, 0)
        for value in bench.sound(0) {
            silence = value == 0 ? silence + 1 : 0
            longest = max(longest, silence)
        }
        #expect(longest <= 60)
    }

    /// Every hundredth packet comes 5 ms too late. Nobody waits that long.
    @Test func tooLateIsNotLost() {
        let talker = TestTalker().with { $0.delay = { packet, _ in packet % 100 == 50 ? 5.2 : 0.2 } }
        let bench = StreamBench(talker, record: [0])
        bench.run(1.1)
        bench.forget()
        bench.run(5)
        #expect((50...51).contains(bench.status.late) && bench.status.lost == 0)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// The same packets arrive over two networks, the second time after their turn. Then nothing is late.
    @Test func everythingArrivesTwice() {
        let talker = TestTalker(sound: numbers)
        let bench = StreamBench(talker, talker.with { $0.delay = { _, _ in 5.2 } }, record: [0])
        bench.run(2.2)
        bench.forget()
        bench.run(1)
        #expect(bench.status == StreamStatus(state: .playing) && isUnbroken(frames(bench.sound(0))))
    }

    /// A new talker has only sent a few frames when something is missing. What the one before it has left in
    /// the ring must not be heard again, neither what was heard already nor what was still to come.
    @Test func anotherTalkerIsNotHeardAgain() throws {
        let loud: Int32 = 8_000_000
        let quiet: Int32 = 1000
        var ring = Ring(position: 9600)
        defer { ring.stream.free() }
        for i in 0..<20 { try ring.take(loud, at: 9600 + Int64(i * 48), number: i) }
        for _ in 0..<10 { #expect(ring.nextBlock().contains { $0 > 0.01 }) }
        try ring.take(quiet, at: ring.position, number: 0, frames: 12)
        let first = ring.nextBlock()
        #expect(first.contains { $0 > 0 } && first.allSatisfy { $0 <= Float(quiet) / 8_388_608 })
        for _ in 0..<20 { #expect(ring.nextBlock().allSatisfy { $0 <= Float(quiet) / 8_388_608 }) }
    }

    /// The ring holds a third of a second. A packet that is further ahead must not overwrite what has not
    /// gone out yet.
    @Test func tooFarAheadDoesNotOverwrite() throws {
        var ring = Ring(position: 9600)
        defer { ring.stream.free() }
        for i in 0..<10 { try ring.take(1000, at: 9600 + Int64(i * 48), number: i) }
        // 16 384 places: these would lie exactly on the first ones.
        try ring.take(8_000_000, at: 9600 + 16_384, number: 351)
        #expect(!ring.stream.has(9600 + 16_384, count: 1) && ring.stream.has(9600, count: 480))
        for _ in 0..<10 { #expect(ring.nextBlock().allSatisfy { $0 > 0 && $0 <= 1000 / 8_388_608 }) }
        // Now there is room for it.
        try ring.take(8_000_000, at: 9600 + 16_416, number: 352)
        #expect(ring.stream.has(9600 + 16_416, count: 48))
    }

    /// Drives a stream with one channel without a bench. Every frame has the same value.
    private struct Ring {
        var stream = ReceivedStream()
        private(set) var position: Int64
        private var block = [Float](repeating: 0, count: 8 * 48)

        init(position: Int64) {
            self.position = position
            stream.startOver(channels: 1)
        }

        /// Number 0 is the first packet of a new talker.
        mutating func take(_ value: Int32, at frame: Int64, number: Int, frames: Int = 48) throws {
            let talker = TestTalker(channels: 1, frames: frames, ssrc: UInt32(value), sound: { _, _ in value })
            try talker.bytes(frame, UInt16(number)).withUnsafeBytes { raw in
                let packet = try #require(RTPPacket(raw))
                let time = FrameTime.duration(ofFrames: frame + Int64(frames))
                if number == 0 {
                    stream.begin(
                        at: frame, packet, frames: frames, punctual: 0, position: position, format: nil, time)
                }
                let isL24 = stream.isL24(packet, raw)
                #expect(isL24)
                stream.take(packet, raw, at: frame, position: position, time)
            }
        }

        /// Zeros if it is silent.
        mutating func nextBlock() -> [Float] {
            defer { position += 48 }
            guard stream.writeBlock(from: position, to: &block) else { return Array(repeating: 0, count: 48) }
            return Array(block.prefix(48))
        }
    }

    // MARK: Gone and back

    @Test("Section 5, case 13: a talker that comes back plays within 3 seconds, with a fade")
    func goneAndBack() {
        let bench = StreamBench(TestTalker(ssrc: 1), record: [0])
        bench.run(1.5)
        bench.forget()
        // The cable was pulled, and the same talker comes back.
        bench.talkers[0].isOn = false
        bench.run(3)
        #expect(bench.state == .gone)
        bench.talkers[0].isOn = true
        bench.run(0.1)
        #expect(bench.status == StreamStatus(state: .playing))
        // It starts again, with another SSRC and quite different timestamps.
        bench.talkers[0].isOn = false
        bench.run(2)
        bench.talkers[0] = bench.talkers[0].with {
            ($0.isOn, $0.ssrc, $0.firstTimestamp, $0.sequenceNumber) = (true, 99, 0x9000_0000, 7)
        }
        bench.run(0.9)
        #expect(bench.state == .gone)
        bench.run(0.4)
        #expect(bench.status == StreamStatus(state: .playing, hasOwnTime: true))
        // The same talker, only its timestamp jumps, first forwards, then backwards.
        for jump in [48_000 * 60, 0 &- 48_000 * 120] as [UInt32] {
            bench.talkers[0].firstTimestamp &+= jump
            bench.run(0.1)
            #expect(bench.sound(0).suffix(480).allSatisfy { $0 == 0 })
            bench.run(1.3)
            #expect(bench.state == .playing && bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
        }
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// All packets are stuck for longer than a second and then arrive in one burst. As soon as they are
    /// punctual again it goes on, without another second of checking.
    @Test func stuckForLongerThanASecond() {
        let talker = TestTalker().with {
            $0.delay = { _, second in (2.0..<3.5).contains(second) ? (3.5 - second) * 1000 + 0.2 : 0.2 }
        }
        let bench = StreamBench(talker, record: [0])
        bench.run(3.49)
        #expect(bench.state == .gone && bench.sound(0).suffix(48_000).allSatisfy { $0 == 0 })
        bench.run(0.05)
        #expect(bench.state == .playing && bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// Afterwards an outage of two seconds must not look better than one of half a second.
    @Test func anOutageLeavesATrace() {
        let gaps = [1.5..<2.4, 3.0..<5.0, 6.0..<9.2]
        let talker = TestTalker().with {
            $0.delay = { _, second in gaps.contains { $0.contains(second) } ? nil : 0.2 }
        }
        let bench = StreamBench(talker)
        var outages: (count: Int, last: Int64) { (bench.stream.pointee.outages, bench.stream.pointee.lastOutage) }
        bench.run(2.6)
        // Below one second the packets count one by one.
        let lost = bench.status.lost
        #expect((899...901).contains(lost) && outages.count == 0)
        bench.run(2.6)
        #expect(bench.state == .playing && bench.status.lost == lost)
        #expect(outages.count == 1 && abs(outages.last - 2_001_000_000) < 2_000_000)
        bench.run(5)
        #expect(bench.state == .playing && outages.count == 2 && abs(outages.last - 3_201_000_000) < 2_000_000)
        // Another stream in its place starts at zero.
        bench.stream.pointee.startOver(channels: 0)
        bench.stream.pointee.startOver(channels: 8)
        bench.run(1.5)
        #expect(bench.status == StreamStatus(state: .playing) && outages.count == 0)
    }

    @Test func removedItFadesOut() {
        let bench = StreamBench(TestTalker(), record: [0])
        // Not exactly where the sine is zero.
        bench.run(1.4936)
        bench.forget()
        bench.run(0.01)
        bench.stream.pointee.startOver(channels: 0)
        bench.run(0.1)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect(bench.sound(0).max()! > 0.4 && bench.sound(0).suffix(480).allSatisfy { $0 == 0 })
        #expect(bench.state == .searching && bench.stream.pointee.talker == nil)
    }

    /// The talker sets its clock back by a few milliseconds and then goes on. That is no other stream.
    @Test(arguments: [240, 480, 700]) func aSmallJumpBack(frames: UInt32) {
        let bench = StreamBench(TestTalker(), record: [0])
        bench.patience = 20 * FrameTime.millisecond
        bench.run(1.5)
        bench.talkers[0].firstTimestamp &-= frames
        for _ in 0..<30 {
            bench.run(0.01)
            #expect(bench.state == .playing)
        }
        bench.forget()
        bench.run(0.1)
        #expect(bench.state == .playing && bench.sound(0).max()! > 0.49)
    }

    // MARK: While it is being checked

    /// The talker starts counting anew while it is being checked, and keeps its SSRC.
    @Test func countsAnewWhileBeingChecked() {
        let bench = StreamBench(TestTalker(sequenceNumber: 30_000, firstTimestamp: 90_000_000))
        bench.run(0.6)
        bench.talkers[0].sequenceNumber = 5
        bench.talkers[0].firstTimestamp = 7
        bench.run(1.3)
        #expect(bench.state == .playing)
    }

    @Test("Section 6, case 14: 300 ms late and then at once is not another rate")
    func aJamWhileBeingChecked() {
        let talker = TestTalker().with {
            $0.delay = { _, second in max(0.2, min(300, (0.8 - second) * 1000)) }
        }
        let bench = StreamBench(talker)
        for i in 1...60 {
            bench.run(0.1)
            if case .otherRate(let rate) = bench.state { Issue.record("\(rate) Hz") }
            if i >= 19 { #expect(bench.state == .playing) }
        }
    }

    // MARK: What it says

    @Test("Section 5: silent packets are something else than no packets")
    func silentIsNotGone() {
        let bench = StreamBench(TestTalker(sound: { _, _ in 0 }))
        #expect(bench.state == .searching)
        bench.run(1.5)
        #expect(bench.state == .playing)
        bench.run(2)
        #expect(bench.state == .silent)
        // The smallest sound there is in 24 bits. After complete silence a single bit looks the same as
        // quiet L16, so the check only lets it through after a second, instead of risking noise.
        let faint: Sound = { channel, frame in channel == 7 && frame % 4800 == 0 ? -1 : 0 }
        let bit: Float = 1 / 8_388_608
        bench.talkers[0].sound = faint
        bench.run(0.2)
        #expect(bench.state == .playing && bench.stream.pointee.takePeak() == 0)
        bench.run(1)
        #expect(bench.stream.pointee.takePeak() == bit && bench.stream.pointee.takePeak() == 0)
        // That happens only once: after the next pause it is there at once.
        bench.talkers[0].sound = { _, _ in 0 }
        bench.run(3)
        #expect(bench.state == .silent)
        _ = bench.stream.pointee.takePeak()
        bench.talkers[0].sound = faint
        bench.run(0.2)
        #expect(bench.state == .playing && bench.stream.pointee.takePeak() == bit)
        bench.talkers[0].isOn = false
        bench.run(0.9)
        #expect(bench.state == .playing)
        bench.run(0.3)
        #expect(bench.state == .gone)
    }

    @Test("Section 5: what we cannot play stays silent and is named", arguments: [
        (TestTalker(frames: 96, rate: 96_000), StreamState.otherRate(96_000)),
        (TestTalker(rate: 44_100), .otherRate(44_100)),
        (TestTalker(channels: 2), .otherChannels(2)),
        (TestTalker(channels: 5), .otherChannels(5)),
        (TestTalker(channels: 1, frames: 192), .otherChannels(1)),
    ])
    func wrongStreamsStaySilent(_ talker: TestTalker, _ state: StreamState) {
        let bench = StreamBench(talker, channels: 8)
        bench.run(0.9)
        #expect(bench.state == .searching)
        bench.run(2)
        #expect(bench.state == state && bench.blocksWithSound == 0)
        bench.talkers[0].isOn = false
        bench.run(1.2)
        #expect(bench.state == .gone)
        // Someone corrects it at the talker: it plays by itself.
        bench.talkers[0] = TestTalker(ssrc: 9, firstTimestamp: 5).with {
            $0.frame = Int64(bench.second * 48_000) / 48 * 48
        }
        bench.run(2.5)
        #expect(bench.state == .playing && bench.blocksWithSound > 500)
    }

    /// No device should do this. It must neither play nor be taken for 48 000.
    @Test func aRateNobodyKnows() {
        let bench = StreamBench(TestTalker(rate: 56_000))
        bench.run(3.9)
        #expect(bench.state == .searching)
        bench.run(1)
        guard case .otherRate(let rate) = bench.state else {
            Issue.record("\(bench.state)")
            return
        }
        #expect(abs(rate - 56_000) < 100 && bench.blocksWithSound == 0)
    }

    /// Payload type 11 is a fixed format: L16 at 44 100. A few of these may come from another program.
    @Test func packetsNobodyCanRead() {
        let bench = StreamBench(TestTalker().with { $0.isOn = false })
        let bytes = TestTalker(payloadType: 11).bytes(0, 0)
        for _ in 0..<99 { bench.deliver(bytes) }
        #expect(bench.state == .searching)
        bench.deliver(bytes)
        #expect(bench.state == .unreadable)
        bench.run(1)
        #expect(bench.state == .gone)
    }

    /// Two bytes instead of three: 8 channels, 48 frames.
    @Test func sixteenBitsOfAnotherLength() {
        let bench = StreamBench(TestTalker().with { $0.isOn = false })
        for i in 0..<100 {
            bench.deliver(Array(TestTalker().bytes(Int64(i) * 48, UInt16(i)).prefix(12 + 768)))
            bench.run(0.001)
        }
        #expect(bench.state == .unreadable && bench.blocksWithSound == 0)
    }

    /// Someone switches the talker to two channels, with the same SSRC and the same timestamps.
    @Test func fewerChannelsWhilePlaying() {
        let bench = StreamBench(TestTalker())
        bench.run(1.5)
        bench.talkers[0].channels = 2
        bench.run(0.1)
        let before = bench.blocksWithSound
        bench.run(1.5)
        #expect(bench.state == .otherChannels(2) && bench.blocksWithSound == before && before > 100)
    }

    /// Eight channels with 12 frames are as long as two with 48. Only the timestamps move differently.
    @Test(arguments: [(2, 48, 8, 12), (8, 48, 2, 192), (1, 48, 4, 12)])
    func otherChannelsWithTheSameLength(channels: Int, frames: Int, newChannels: Int, newFrames: Int) {
        let bench = StreamBench(TestTalker(channels: channels, frames: frames))
        bench.run(1.5)
        #expect(bench.state == .playing)
        bench.talkers[0].channels = newChannels
        bench.talkers[0].frames = newFrames
        bench.run(0.1)
        let before = bench.blocksWithSound
        bench.run(1.5)
        #expect(bench.state == .otherChannels(newChannels) && bench.blocksWithSound == before)
    }

    // MARK: What a receiver asks

    /// When to wait for a packet, and for how long. The bench does not need this, a real receiver does.
    @Test func tellsWhenAPacketIsExpected() throws {
        let zero = 5 * FrameTime.second
        func arrival(_ frame: Int64, late: Double = 0) -> Int64 {
            zero + FrameTime.duration(ofFrames: frame + 48) + Int64(late * 1e6)
        }
        var stream = ReceivedStream()
        defer { stream.free() }
        stream.startOver(channels: 2)
        func deliver(_ number: Int, late: Double = 0) throws {
            let frame = Int64(960 + number * 48)
            let bytes = TestTalker(channels: 2).bytes(frame, UInt16(number))
            try bytes.withUnsafeBytes { raw in
                let packet = try #require(RTPPacket(raw))
                let time = arrival(frame, late: late)
                if number == 0 {
                    stream.begin(
                        at: frame, packet, frames: 48, punctual: zero, position: 960, format: nil, time)
                } else {
                    let continues = stream.continues(packet, time, tolerance: 0)
                    #expect(continues)
                }
                let isL24 = stream.isL24(packet, raw)
                #expect(isL24)
                stream.take(packet, raw, at: frame, position: 960, time)
            }
        }
        #expect(!stream.isRunning(at: zero))
        try deliver(0)
        #expect(stream.end == 1008 && stream.lateness == 0 && stream.has(960, count: 48))
        #expect(!stream.has(961, count: 48) && !stream.has(912, count: 48))
        // Up to its end it is all here. One frame more needs the next packet, 49 more the one after it.
        for (limit, frame) in [(1008, 960), (1009, 1008), (1056, 1008), (1057, 1056), (961, 960), (960, 912)] {
            #expect(stream.expectedArrival(of: Int64(limit)) == arrival(Int64(frame)), "\(limit)")
        }
        try deliver(1, late: 1.5)
        #expect(stream.lateness == 1_500_000 && stream.expectedArrival(of: 1057) == arrival(1056))
        // An overtaken one does not change how late the furthest one was.
        try deliver(3)
        #expect(stream.lateness == 0 && !stream.has(1056, count: 48) && stream.has(1104, count: 48))
        try deliver(2, late: 1.2)
        #expect(stream.lateness == 0 && stream.has(960, count: 192) && stream.end == 1152)
        let last = arrival(1104)
        #expect(stream.isRunning(at: last + 19_999_999) && !stream.isRunning(at: last + 21_000_000))
    }

    // MARK: Memory

    /// Loss, a pause with a new talker, and L16: everything that happens on a real-time thread.
    @Test("Architecture: the real-time path allocates no memory")
    func neverAllocates() {
        var packets: [(time: Int64, bytes: [UInt8])] = []
        for i in 0..<6000 where i % 50 != 7 && !(2000..<2300).contains(i) {
            var talker = TestTalker()
            if i >= 2000 { (talker.ssrc, talker.firstTimestamp) = (2, 9_999_999) }
            if i >= 4500 { (talker.channels, talker.bits) = (12, 16) }
            let bytes = talker.bytes(Int64(i) * 48, UInt16(i))
            packets.append((FrameTime.second + Int64(i + 1) * FrameTime.millisecond, bytes))
        }
        let bench = StreamBench(TestTalker())
        var blocks = 0
        var sum: Float = 0
        var states = (playing: 0, gone: 0, unreadable: 0)
        let allocations = AllocationCounter.count {
            for packet in packets {
                packet.bytes.withUnsafeBytes { bench.take($0, arrival: packet.time) }
                while let time = bench.nextBlockTime, time <= packet.time {
                    if bench.nextBlock() { (blocks, sum) = (blocks + 1, sum + bench.block[7 * 48]) }
                }
                sum += bench.stream.pointee.takePeak()
                switch bench.stream.pointee.status(at: packet.time).state {
                case .playing: states.playing += 1
                case .gone: states.gone += 1
                case .unreadable: states.unreadable += 1
                default: break
                }
            }
        }
        #expect(allocations == 0)
        // Otherwise this test would prove nothing.
        #expect(blocks > 1800 && sum > 0 && states.playing > 1800 && states.gone > 900 && states.unreadable > 400)
    }
}
