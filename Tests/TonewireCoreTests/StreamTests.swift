// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// From the packets of one stream to its sound, in artificial time. Sometimes another stream runs next to
/// it, because that shows what happens while one is missing. "Case" is the number in the test list of the
/// SPEC.
@Suite struct StreamTests {
    private func frames(_ sound: [Float], channel: Int = 0, stream: Int = 0) -> [Int64] {
        sound.map { frame(in: $0, channel: channel, stream: stream) }
    }

    // MARK: Whom it listens to

    @Test("Section 2: garbage is never heard")
    func garbageIsNeverHeard() {
        var random = SeededRandom(1)
        let bench = ReceiverBench(TestTalker().with { $0.isOn = false })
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
        #expect(bench.blocksWithSound == 0 && [.searching, .unreadable].contains(bench.state()))
        // And in the middle of good sound: it goes on, and none of the garbage gets through.
        let middle = ReceiverBench(TestTalker(), record: [0])
        middle.run(1.5)
        middle.forget()
        let other = TestTalker(ssrc: 77, sound: { _, _ in 8_000_000 }).bytes(0, 0)
        for _ in 0..<500 {
            middle.deliver((0..<1164).map { _ in UInt8.random(in: 0...255, using: &random) })
            middle.deliver(other)
            middle.run(0.001)
        }
        #expect(largestStep(middle.sound(0)) <= undisturbedStep(440, level: 0.5) && middle.state() == .playing)
        #expect(middle.sound(0).max()! > 0.49)
    }

    @Test("Section 4: a stream entered by hand plays with the payload type that arrives")
    func payloadTypeComesFromThePacket() {
        let bench = ReceiverBench(TestTalker(), record: [0])
        bench.run(1.2)
        #expect(bench.status() == StreamStatus(state: .playing))
        #expect(bench.receiver.talker(in: 0)?.payloadType == 99)
        // Another one next to it does not count as long as the first one plays, even if everything
        // else is the same. Neither does another talker.
        let first = bench.talkers[0]!
        for (payloadType, ssrc) in [(UInt8(96), first.ssrc), (99, 77)] {
            bench.talkers[100] = bench.talkers[0]!.with {
                $0.payloadType = payloadType
                $0.ssrc = ssrc
                $0.sound = { _, _ in 8_000_000 }
                $0.delay = { _, _ in 0.1 }
            }
            bench.run(0.1)
            bench.forget()
            bench.run(0.3)
            #expect(bench.sound(0).max()! < 0.51 && bench.sound(0).max()! > 0.49 && bench.status().lost == 0)
        }
        bench.talkers[100] = nil
        // It starts again and takes another one.
        bench.talkers[0]!.isOn = false
        bench.run(3)
        #expect(bench.state() == .gone)
        bench.talkers[0] = bench.talkers[0]!.with {
            ($0.isOn, $0.payloadType, $0.ssrc) = (true, 97, 5)
            ($0.firstTimestamp, $0.sequenceNumber) = (3_000_000_000, 40_000)
        }
        bench.run(1.2)
        #expect(bench.state() == .playing && bench.status().lost == 0)
        #expect(bench.receiver.talker(in: 0)! == (5, 97))
    }

    /// A second talker sends in between all the time. It gets its turn only when the first one is gone. It
    /// may also be the same device, which has another address now.
    @Test(arguments: ["192.0.2.1", "192.0.2.77"]) func anotherTalkerOnlyAfterSilence(from source: String) {
        let bench = ReceiverBench(TestTalker(ssrc: 1, sound: numbers()), record: [0])
        bench.run(1.2)
        bench.forget()
        let second = TestTalker(ssrc: 2, sound: numbers(1))
        func deliver(_ range: Range<Int>) {
            for i in range {
                bench.deliver(
                    second.bytes(Int64(i) * 48, UInt16(truncatingIfNeeded: i)), from: address(source))
                bench.run(0.001)
            }
        }
        deliver(0..<1500)
        #expect(!frames(bench.sound(0)).contains(-1) && bench.sound(0).count > 70_000)
        bench.talkers[0]!.isOn = false
        deliver(1500..<3000)
        #expect(bench.state() == .playing && frame(in: bench.sound(0).last!, channel: 0, stream: 1) != -1)
    }

    /// Whoever wants to know whether an announcement fits the packets asks for this.
    @Test("Of what cannot be played, the size of a frame is known", arguments: 1...8)
    func sizeOfAFrame(channels: Int) throws {
        for (format, size) in [(SampleFormat.l24, 3), (.l16, 2)] {
            for frames in [6, 48] {
                let talker = TestTalker(channels: channels, frames: frames, bits: size * 8)
                let other = try #require(ExpectedStream(format: format, channels: channels % 8 + 1))
                let bench = ReceiverBench(talker, expecting: other)
                bench.run(0.1)
                // Long before anybody knows what it is.
                #expect(bench.state() == .searching && bench.status().bytesPerFrame == channels * size)
                bench.run(2)
                #expect(bench.state() == .otherChannels(channels) || format == .l16)
                #expect(bench.status().bytesPerFrame == channels * size && bench.blocks.isEmpty)
                bench.talkers[0]!.isOn = false
                bench.run(1.5)
                #expect(bench.status().bytesPerFrame == nil)
            }
        }
        let bench = ReceiverBench(TestTalker(channels: channels))
        bench.run(3)
        #expect(bench.state() == .playing && bench.status().bytesPerFrame == nil)
        // Every other packet is lost. Then the step from one to the next is twice as long, and says nothing.
        let holes = ReceiverBench(
            TestTalker(channels: channels).with { $0.delay = { packet, _ in packet % 2 == 0 ? 0.2 : nil } },
            expecting: ExpectedStream(format: .l24, channels: channels % 8 + 1))
        for _ in 0..<20 {
            holes.run(0.1)
            #expect(holes.status().bytesPerFrame == nil)
        }
        // Two talkers in turn: nothing regular.
        let mixed = ReceiverBench(TestTalker(channels: channels), expecting: nil)
        mixed.receiver.expect(ExpectedStream(format: .l24, channels: channels % 8 + 1), in: 0)
        let second = TestTalker(channels: channels % 8 + 1, ssrc: 9)
        for i in 0..<500 {
            mixed.run(0.001)
            mixed.deliver(second.bytes(Int64(i) * 48, UInt16(i)))
            #expect(mixed.status().bytesPerFrame == nil || mixed.status().bytesPerFrame == 3 * channels)
        }
    }

    /// A single wrong packet claims to be much further, and its sequence number and timestamp fit
    /// together. If it were believed, all real ones would count as overtaken for up to 33 seconds.
    @Test(arguments: [1000, 16_383, 32_766]) func aPacketFromTheFuture(packets: Int) {
        let bench = ReceiverBench(
            TestTalker(sequenceNumber: 60_000, firstTimestamp: 4_294_000_000), record: [0])
        func deliverWrongOne() {
            let talker = bench.talkers[0]!
            let frame = talker.frame + Int64(packets * talker.frames)
            bench.deliver(talker.bytes(frame, talker.sequenceNumber &+ UInt16(packets)))
        }
        bench.run(0.5)
        deliverWrongOne()
        bench.run(0.02)
        deliverWrongOne()
        bench.run(1.2)
        #expect(bench.state() == .playing)
        bench.forget()
        for _ in 0..<20 {
            deliverWrongOne()
            bench.run(0.05)
        }
        #expect(bench.status() == StreamStatus(state: .playing))
        #expect(bench.blocks.count > 990 && bench.blocks.allSatisfy { $0.audible == 1 })
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    // MARK: Every frame in its place

    @Test("Section 2, case 7: L24 with 1 to 8 channels, every channel in the right place", arguments: 1...8)
    func channelsInTheRightPlace(channels: Int) {
        let bench = ReceiverBench(TestTalker(channels: channels, sound: numbers()), record: Set(0..<channels))
        bench.run(2.2)
        bench.forget()
        bench.run(0.5)
        let first = frames(bench.sound(0))
        #expect(isUnbroken(first) && first.count > 23_000)
        for channel in 1..<8 where channel < channels {
            #expect(frames(bench.sound(channel), channel: channel) == first, "\(channel)")
        }
        #expect(bench.status() == StreamStatus(state: .playing))
        #expect(bench.receiver.channels(in: 0) == channels)
    }

    @Test func countersWrapAround() {
        let talker = TestTalker(sequenceNumber: 64_036, firstTimestamp: .max - 110_000, sound: numbers())
        let bench = ReceiverBench(talker, record: [0])
        bench.run(2.2)
        bench.forget()
        bench.run(1)
        let heard = frames(bench.sound(0))
        #expect(isUnbroken(heard) && heard.count > 47_000)
        #expect(bench.status() == StreamStatus(state: .playing))
    }

    // MARK: What is missing

    @Test("Section 5, case 10: lost and swapped packets do not click, and losses are counted",
          arguments: [true, false])
    func lostAndSwappedPackets(isAlone: Bool) {
        var random = SeededRandom(4)
        let lost = Set((0..<200).map { _ in Int.random(in: 1200..<21_000, using: &random) })
        let swapped = Set((0..<200).map { _ in Int.random(in: 1200..<21_000, using: &random) }).subtracting(lost)
        let disturbed = TestTalker(ssrc: 1).with {
            $0.delay = { packet, _ in lost.contains(packet) ? nil : swapped.contains(packet) ? 1.3 : 0.2 }
        }
        let bench = ReceiverBench(
            isAlone ? [0: disturbed] : [0: disturbed, 1: TestTalker(ssrc: 2)], record: [0, 7, 8])
        bench.run(1.1)
        bench.forget()
        bench.run(20)
        #expect(bench.status() == StreamStatus(state: .playing, lost: lost.count))
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect(largestStep(bench.sound(7)) <= allowedStep(720, level: 0.5))
        // This much is really missing: 1 ms, and then it fades in for 5 ms. It is never silent for longer.
        var (silence, longest) = (0, 0)
        for value in bench.sound(0) {
            silence = value == 0 ? silence + 1 : 0
            longest = max(longest, silence)
        }
        #expect(longest <= 60 && bench.unsteadiness < 1000)
        if !isAlone {
            #expect(largestStep(bench.sound(0, slot: 1)) <= undisturbedStep(440, level: 0.5))
            #expect(bench.status(1) == StreamStatus(state: .playing))
        }
    }

    /// Every hundredth packet comes 5 ms too late. The other stream goes on, so nobody waits that long.
    @Test func tooLateIsNotLost() {
        let talker = TestTalker(ssrc: 1).with { $0.delay = { packet, _ in packet % 100 == 50 ? 5.2 : 0.2 } }
        let bench = ReceiverBench([0: talker, 1: TestTalker(ssrc: 2, sound: numbers(1))], record: [0, 8])
        bench.run(1.1)
        bench.forget()
        bench.run(5)
        #expect((50...51).contains(bench.status().late) && bench.status().lost == 0)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect(bench.status(1).late == 0 && isUnbroken(frames(bench.sound(0, slot: 1), stream: 1)))
    }

    /// The same packets arrive over two networks, the second time after their turn. Then nothing is late.
    @Test func everythingArrivesTwice() {
        let talker = TestTalker(sound: numbers())
        let bench = ReceiverBench([0: talker, 100: talker.with {
            $0.delay = { _, _ in 5.2 }
            $0.source = address("192.0.2.2")
        }], record: [0])
        bench.run(2.2)
        bench.forget()
        bench.run(1)
        #expect(bench.status() == StreamStatus(state: .playing) && isUnbroken(frames(bench.sound(0))))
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

    /// Drives a stream with one channel without a receiver. Every frame has the same value.
    private struct Ring {
        var stream = ReceivedStream()
        private(set) var position: Int64
        private var block = [Float](repeating: 0, count: 8 * 48)

        init(position: Int64) {
            self.position = position
            stream.startOver(expecting: l24(1))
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
                let isInFormat = stream.isInFormat(packet, raw)
                #expect(isInFormat)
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
        let bench = ReceiverBench(
            [0: TestTalker(ssrc: 1), 1: TestTalker(ssrc: 2, sound: numbers(1))], record: [0, 8])
        bench.run(1.5)
        bench.forget()
        // The cable was pulled, and the same talker comes back.
        bench.talkers[0]!.isOn = false
        bench.run(3)
        #expect(bench.state() == .gone && bench.state(1) == .playing)
        // Nobody waits for the missing one any more.
        #expect(bench.blocks.suffix(2000).allSatisfy { $0.delay < 1_300_000 })
        bench.talkers[0]!.isOn = true
        bench.run(0.1)
        #expect(bench.status() == StreamStatus(state: .playing))
        // It starts again, with another SSRC and quite different timestamps.
        bench.talkers[0]!.isOn = false
        bench.run(2)
        bench.talkers[0] = bench.talkers[0]!.with {
            ($0.isOn, $0.ssrc, $0.firstTimestamp, $0.sequenceNumber) = (true, 99, 0x9000_0000, 7)
        }
        bench.run(0.9)
        #expect(bench.state() == .gone)
        bench.run(0.4)
        #expect(bench.status() == StreamStatus(state: .playing, hasOwnTime: true))
        // The same talker, only its timestamp jumps, first forwards, then backwards.
        for jump in [48_000 * 60, 0 &- 48_000 * 120] as [UInt32] {
            bench.talkers[0]!.firstTimestamp &+= jump
            bench.run(0.1)
            #expect(bench.sound(0).suffix(480).allSatisfy { $0 == 0 })
            bench.run(1.3)
            #expect(bench.state() == .playing && bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
        }
        // The other one did not notice any of it.
        #expect(isUnbroken(frames(bench.sound(0, slot: 1), stream: 1)) && bench.unsteadiness < 1000)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// All packets are stuck for longer than a second and then arrive in one burst. As soon as they are
    /// punctual again it goes on, without another second of checking.
    @Test func stuckForLongerThanASecond() {
        let talker = TestTalker(ssrc: 1).with {
            $0.delay = { _, second in (2.0..<3.5).contains(second) ? (3.5 - second) * 1000 + 0.2 : 0.2 }
        }
        let bench = ReceiverBench([0: talker, 1: TestTalker(ssrc: 2)], record: [0])
        bench.run(3.49)
        #expect(bench.state() == .gone && bench.sound(0).suffix(48_000).allSatisfy { $0 == 0 })
        bench.run(0.05)
        #expect(bench.state() == .playing && bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// What is missing shows in the timestamps, not in the numbers. Everything arrives on time here.
    ///
    /// `packets`: so many the timestamp jumps ahead after a while, and so many the number does.
    @Test("What never came is counted by the timestamp, in packets of its length", arguments: [
        (0, 0, 0), (13, 0, 13), (0, 13, 0), (13, 13, 13), (5, 13, 5), (1, 0, 1), (60, 0, 60), (60, 60, 60),
    ], [48, 12])
    func lostByTimestamp(_ jump: (time: Int64, number: UInt16, lost: Int), frames: Int) {
        let talker = TestTalker(channels: 2, frames: frames)
        let bench = ReceiverBench(talker, record: [0])
        bench.talkers[0]!.isOn = false
        var (frame, number) = (Int64(0), UInt16(65_000))
        func send(_ seconds: Double) {
            for _ in 0..<Int(seconds * 48_000) / frames {
                bench.run(Double(frames) / 48_000)
                bench.deliver(talker.bytes(frame, number))
                frame += Int64(frames)
                number &+= 1
            }
        }
        send(2)
        #expect(bench.state() == .playing && bench.status().lost == 0)
        // The talker stood still for so long, and left out what it could not send in that time.
        bench.run(Double(jump.time) * Double(frames) / 48_000)
        frame += jump.time * Int64(frames)
        number &+= jump.number
        send(2)
        #expect(bench.state() == .playing && bench.status().lost == jump.lost, "\(bench.status())")
        #expect(bench.receiver.outages(in: 0).count == 0)
    }

    @Test("Two packets change places: nothing is lost, and nothing is counted twice") func swappedIsNotLost() {
        let talker = TestTalker(channels: 1).with {
            // Every tenth packet comes after the next two. Every hundredth never.
            $0.delay = { packet, _ in packet % 100 == 50 ? nil : packet % 10 == 0 ? 2.3 : 0.2 }
        }
        let bench = ReceiverBench(talker)
        bench.run(10)
        #expect(bench.state() == .playing && (85...100).contains(bench.status().lost), "\(bench.status())")
    }

    @Test("A pause that somebody wanted is an outage. Nothing of it was lost", arguments: [1.5, 33, 70])
    func aPauseIsNotLost(seconds: Double) {
        let talker = TestTalker(channels: 1).with {
            // The same SSRC, and the numbers and timestamps go on, as if it had sent all the time.
            $0.delay = { _, second in (3..<3 + seconds).contains(second) ? nil : 0.2 }
        }
        for isAnew in [false, true] {
            let bench = ReceiverBench(talker)
            bench.run(3)
            if isAnew {
                // Or it only counts what it has really sent.
                bench.talkers[0]!.isOn = false
                bench.run(seconds)
                bench.talkers[0] = bench.talkers[0]!.with {
                    ($0.isOn, $0.delay) = (true, { _, _ in 0.2 })
                    $0.sequenceNumber = 3000
                }
            } else { bench.run(seconds) }
            bench.run(3)
            #expect(bench.state() == .playing && bench.status().lost == 0, "\(bench.status())")
            #expect(bench.receiver.outages(in: 0).count == 1)
        }
    }

    /// Afterwards an outage of two seconds must not look better than one of half a second.
    @Test func anOutageLeavesATrace() {
        let gaps = [1.5..<2.4, 3.0..<5.0, 6.0..<9.2]
        let talker = TestTalker(ssrc: 1).with {
            $0.delay = { _, second in gaps.contains { $0.contains(second) } ? nil : 0.2 }
        }
        let bench = ReceiverBench([0: talker, 1: TestTalker(ssrc: 2)])
        var outages: (count: Int, last: Int64) { bench.receiver.outages(in: 0) }
        bench.run(2.6)
        // Below one second the packets count one by one.
        let lost = bench.status().lost
        #expect((899...901).contains(lost) && outages.count == 0)
        bench.run(2.6)
        #expect(bench.state() == .playing && bench.status().lost == lost)
        #expect(outages.count == 1 && abs(outages.last - 2_001_000_000) < 2_000_000)
        bench.run(5)
        #expect(bench.state() == .playing && outages.count == 2 && abs(outages.last - 3_201_000_000) < 2_000_000)
        #expect(bench.receiver.outages(in: 1).count == 0)
        // Another stream in its place starts at zero.
        bench.receiver.expect(nil, in: 0)
        bench.receiver.expect(l24(8), in: 0)
        bench.run(1.5)
        #expect(bench.status() == StreamStatus(state: .playing) && outages.count == 0)
    }

    @Test func removedItFadesOut() {
        let bench = ReceiverBench([0: TestTalker(ssrc: 1), 1: TestTalker(ssrc: 2)], record: [0, 8])
        // Not exactly where the sine is zero.
        bench.run(1.4936)
        bench.forget()
        bench.run(0.01)
        bench.receiver.expect(nil, in: 0)
        bench.run(0.1)
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
        #expect(bench.sound(0).max()! > 0.4 && bench.sound(0).suffix(480).allSatisfy { $0 == 0 })
        #expect(bench.blocks.last?.audible == 2 && bench.sound(0, slot: 1).suffix(480).contains { $0 > 0.4 })
        #expect(bench.state() == .searching && bench.receiver.talker(in: 0) == nil)
    }

    /// The talker sets its clock back by a few milliseconds and then goes on. That is no other stream.
    @Test(arguments: [240, 480, 700]) func aSmallJumpBack(frames: UInt32) {
        let bench = ReceiverBench(TestTalker(), record: [0])
        bench.run(1.5)
        bench.talkers[0]!.firstTimestamp &-= frames
        bench.run(0.3)
        bench.forget()
        bench.run(0.1)
        #expect(bench.state() == .playing && bench.sound(0).max()! > 0.49)
    }

    // MARK: While it is being checked

    /// The talker starts counting anew while it is being checked, and keeps its SSRC.
    @Test func countsAnewWhileBeingChecked() {
        let bench = ReceiverBench(TestTalker(sequenceNumber: 30_000, firstTimestamp: 90_000_000))
        bench.run(0.6)
        bench.talkers[0]!.sequenceNumber = 5
        bench.talkers[0]!.firstTimestamp = 7
        bench.run(1.3)
        #expect(bench.state() == .playing)
    }

    @Test("Section 6, case 14: 300 ms late and then at once is not another rate")
    func aJamWhileBeingChecked() {
        let talker = TestTalker().with {
            $0.delay = { _, second in max(0.2, min(300, (0.8 - second) * 1000)) }
        }
        let bench = ReceiverBench(talker)
        for _ in 0..<60 {
            bench.run(0.1)
            if case .otherRate(let rate) = bench.state() { Issue.record("\(rate) Hz") }
        }
        #expect(bench.state() == .playing && bench.blocks.first!.out - bench.beginning < 1_900_000_000)
    }

    // MARK: What it says

    @Test("Section 5: silent packets are something else than no packets")
    func silentIsNotGone() {
        let bench = ReceiverBench(TestTalker(sound: { _, _ in 0 }))
        func peak() -> Float { bench.receiver.takePeak(in: 0) }
        #expect(bench.state() == .searching)
        bench.run(1.5)
        #expect(bench.state() == .playing)
        bench.run(2)
        #expect(bench.state() == .silent)
        // The smallest sound there is in 24 bits. After complete silence a single bit looks the same as
        // quiet L16, so the check only lets it through after a second, instead of risking noise.
        let faint: Sound = { channel, frame in channel == 7 && frame % 4800 == 0 ? -1 : 0 }
        let bit: Float = 1 / 8_388_608
        bench.talkers[0]!.sound = faint
        bench.run(0.2)
        #expect(bench.state() == .playing && peak() == 0)
        bench.run(1)
        #expect(peak() == bit && peak() == 0)
        // That happens only once: after the next pause it is there at once.
        bench.talkers[0]!.sound = { _, _ in 0 }
        bench.run(3)
        #expect(bench.state() == .silent)
        _ = peak()
        bench.talkers[0]!.sound = faint
        bench.run(0.2)
        #expect(bench.state() == .playing && peak() == bit)
        bench.talkers[0]!.isOn = false
        bench.run(0.9)
        #expect(bench.state() == .playing)
        bench.run(0.3)
        #expect(bench.state() == .gone)
    }

    @Test("Section 5: what we cannot play stays silent and is named", arguments: [
        (TestTalker(frames: 96, rate: 96_000), StreamState.otherRate(96_000)),
        (TestTalker(rate: 44_100), .otherRate(44_100)),
        (TestTalker(channels: 2), .otherChannels(2)),
        (TestTalker(channels: 5), .otherChannels(5)),
        (TestTalker(channels: 1, frames: 192), .otherChannels(1)),
    ])
    func wrongStreamsStaySilent(_ talker: TestTalker, _ state: StreamState) {
        let bench = ReceiverBench(talker, expecting: l24(8))
        bench.run(0.9)
        #expect(bench.state() == .searching)
        bench.run(2)
        #expect(bench.state() == state && bench.blocks.isEmpty)
        bench.talkers[0]!.isOn = false
        bench.run(1.2)
        #expect(bench.state() == .gone)
        // Someone corrects it at the talker: it plays by itself.
        bench.talkers[0] = TestTalker(ssrc: 9, firstTimestamp: 5).with {
            $0.frame = Int64(bench.second * 48_000) / 48 * 48
        }
        bench.run(2.5)
        #expect(bench.state() == .playing && bench.blocks.count > 500)
    }

    /// No device should do this. It must neither play nor be taken for 48 000.
    @Test func aRateNobodyKnows() {
        let bench = ReceiverBench(TestTalker(rate: 56_000))
        bench.run(3.9)
        #expect(bench.state() == .searching)
        bench.run(1)
        guard case .otherRate(let rate) = bench.state() else {
            Issue.record("\(bench.state())")
            return
        }
        #expect(abs(rate - 56_000) < 100 && bench.blocks.isEmpty)
    }

    /// Payload type 11 is a fixed format: L16 at 44 100. A few of these may come from another program.
    @Test func packetsNobodyCanRead() {
        let bench = ReceiverBench(TestTalker().with { $0.isOn = false })
        let bytes = TestTalker(payloadType: 11).bytes(0, 0)
        for _ in 0..<99 { bench.deliver(bytes) }
        #expect(bench.state() == .searching)
        bench.deliver(bytes)
        #expect(bench.state() == .unreadable)
        bench.run(1)
        #expect(bench.state() == .gone)
    }

    /// Someone switches the talker to two channels, with the same SSRC and the same timestamps.
    @Test func fewerChannelsWhilePlaying() {
        let bench = ReceiverBench(TestTalker())
        bench.run(1.5)
        bench.talkers[0]!.channels = 2
        bench.run(0.1)
        let before = bench.blocks.count
        bench.run(1.5)
        #expect(bench.state() == .otherChannels(2) && bench.blocks.count == before && before > 100)
    }

    /// Eight channels with 12 frames are as long as two with 48. Only the timestamps move differently.
    @Test(arguments: [(2, 48, 8, 12), (8, 48, 2, 192), (1, 48, 4, 12)])
    func otherChannelsWithTheSameLength(channels: Int, frames: Int, newChannels: Int, newFrames: Int) {
        let bench = ReceiverBench(TestTalker(channels: channels, frames: frames))
        bench.run(1.5)
        #expect(bench.state() == .playing)
        bench.talkers[0]!.channels = newChannels
        bench.talkers[0]!.frames = newFrames
        bench.run(0.1)
        let before = bench.blocks.count
        bench.run(1.5)
        #expect(bench.state() == .otherChannels(newChannels) && bench.blocks.count == before)
    }

    // MARK: What a receiver asks

    /// When to wait for a packet, and for how long.
    @Test func tellsWhenAPacketIsExpected() throws {
        let zero = 5 * FrameTime.second
        func arrival(_ frame: Int64, late: Double = 0) -> Int64 {
            zero + FrameTime.duration(ofFrames: frame + 48) + Int64(late * 1e6)
        }
        var stream = ReceivedStream()
        defer { stream.free() }
        stream.startOver(expecting: l24(2))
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
                let isInFormat = stream.isInFormat(packet, raw)
                #expect(isInFormat)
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
}
