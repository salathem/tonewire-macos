// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// Several streams on one timeline, in artificial time.
@Suite struct ReceiverTests {
    private func frames(_ bench: ReceiverBench, slot: Int, channel: Int = 0, stream: Int) -> [Int64] {
        bench.sound(channel, slot: slot).map { frame(in: $0, channel: channel, stream: stream) }
    }

    // MARK: On top of each other

    /// The second one comes later than the first, or earlier.
    @Test(arguments: [0.0, 1.5, 6.0, -4.0]) func twoStreamsLieOnEachOther(later: Double) throws {
        let first = TestTalker(ssrc: 1, firstTimestamp: 777, sound: numbers(0)).with { $0.delay = { _, _ in 5 } }
        let second = TestTalker(ssrc: 2, sequenceNumber: 60_000, firstTimestamp: 777, sound: numbers(1))
            .with { $0.delay = { _, _ in 5 + later } }
        let bench = ReceiverBench([0: first, 1: second], record: Set(0..<16))
        bench.run(1.5)
        bench.forget()
        bench.run(1)
        #expect(bench.blocks.count >= 995 && bench.blocks.allSatisfy { $0.audible == 3 })
        let expected = frames(bench, slot: 0, stream: 0)
        #expect(isUnbroken(expected))
        for channel in 0..<8 {
            for slot in 0...1 {
                #expect(frames(bench, slot: slot, channel: channel, stream: slot) == expected, "\(slot) \(channel)")
            }
        }
        for slot in 0...1 { #expect(bench.status(slot) == StreamStatus(state: .playing)) }
        // A block goes out as soon as the later one is there.
        let last = try #require(bench.blocks.last)
        #expect(abs(Double(last.delay) / 1e6 - 1 - max(0, later, -later)) < 0.1)
    }

    /// AES67 allows more than 1 ms per packet, and less. The borders of the packets lie elsewhere too.
    @Test(arguments: [4, 6, 12, 16, 48, 192]) func otherPacketLengthsFit(length: Int) {
        let first = TestTalker(ssrc: 1, firstTimestamp: 1000, sound: numbers(0))
        let second = TestTalker(frames: length, ssrc: 2, firstTimestamp: 1000 &- 20)
            .with { $0.sound = { channel, frame in numbers(1)(channel, frame - 20) } }
        let bench = ReceiverBench([0: first, 3: second], record: [0, 24, 31])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        let expected = frames(bench, slot: 0, stream: 0)
        #expect(isUnbroken(expected) && bench.blocks.count >= 490)
        #expect(frames(bench, slot: 3, stream: 1) == expected)
        #expect(frames(bench, slot: 3, channel: 7, stream: 1) == expected)
        #expect(bench.status(3) == StreamStatus(state: .playing))
    }

    @Test("Section 2: L24 and L16 lie on each other to the frame") func bothFormatsFit() {
        let bench = ReceiverBench([
            0: TestTalker(ssrc: 1, firstTimestamp: 5, sound: numbers(0)),
            1: TestTalker(channels: 2, ssrc: 2, firstTimestamp: 5, sound: numbers16, bits: 16),
        ], record: [0, 8, 9])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        let expected = frames(bench, slot: 0, stream: 0).map { $0 % 4096 }
        #expect(expected.count > 23_000 && bench.sound(0, slot: 1).map { frame16(in: $0, channel: 0) } == expected)
        #expect(bench.sound(1, slot: 1).map { frame16(in: $0, channel: 1) } == expected)
    }

    /// The network holds everything back for 15 ms once a second, and then it comes close together. Nothing is
    /// lost. Everything of the second stream comes 0.3 ms after the first.
    @Test func everythingStallsBriefly() {
        func delay(_ more: Double) -> @Sendable (Int, Double) -> Double? {
            { packet, _ in 0.2 + more + max(0, 15 - 0.95 * Double(packet % 1000)) }
        }
        let bench = ReceiverBench([
            0: TestTalker(ssrc: 1, sound: numbers(0)).with { $0.delay = delay(0) },
            1: TestTalker(ssrc: 2, sound: numbers(1)).with { $0.delay = delay(0.3) },
        ], record: [0, 8])
        bench.run(1.5)
        bench.forget()
        bench.run(3)
        for slot in 0...1 {
            #expect(isUnbroken(frames(bench, slot: slot, stream: slot)))
            #expect(bench.status(slot) == StreamStatus(state: .playing))
        }
    }

    /// The second one comes a little later. So when the counters wrap around, one is already past it and the
    /// other is not.
    @Test func countersWrapAroundOneAfterTheOther() {
        let first = TestTalker(
            ssrc: 1, sequenceNumber: 64_036, firstTimestamp: UInt32.max - 70_000, sound: numbers(0))
        let second = first.with {
            ($0.ssrc, $0.sequenceNumber, $0.sound) = (2, 64_500, numbers(1))
            $0.delay = { _, _ in 1.7 }
        }
        let bench = ReceiverBench([0: first, 1: second], record: [0, 8])
        bench.run(1.2)
        bench.forget()
        bench.run(2)
        for slot in 0...1 {
            let heard = frames(bench, slot: slot, stream: slot)
            #expect(isUnbroken(heard) && heard.count > 95_000)
            #expect(bench.status(slot) == StreamStatus(state: .playing))
        }
    }

    // MARK: Everything stops

    @Test func allStartAgain() {
        let bench = ReceiverBench([0: TestTalker(ssrc: 1), 1: TestTalker(ssrc: 2)])
        bench.run(1.5)
        for slot in 0...1 { bench.talkers[slot]!.isOn = false }
        bench.run(5)
        let before = bench.blocks.count
        bench.run(1)
        #expect(bench.blocks.count == before && bench.receiver.deadline(at: bench.now) == nil)
        for slot in 0...1 {
            #expect(bench.state(slot) == .gone)
            bench.talkers[slot] = bench.talkers[slot]!.with {
                ($0.isOn, $0.firstTimestamp) = (true, 123_456)
                $0.ssrc += 10
            }
        }
        bench.run(1.5)
        for slot in 0...1 { #expect(bench.status(slot) == StreamStatus(state: .playing)) }
    }

    /// Both are gone. One starts again with quite different timestamps, so the timeline begins anew with it. Then
    /// the other one comes back just as it was. It must find its place again, and not disturb the first one.
    @Test func theOthersFindTheirPlaceAgain() {
        let bench = ReceiverBench(
            [0: TestTalker(ssrc: 1, firstTimestamp: 9_000_000, sound: numbers(0)),
             1: TestTalker(ssrc: 2, firstTimestamp: 9_000_000, sound: numbers(1))], record: [0, 8])
        bench.run(1.5)
        for slot in 0...1 { bench.talkers[slot]!.isOn = false }
        bench.run(2)
        // 100 seconds earlier.
        bench.talkers[1] = bench.talkers[1]!.with { ($0.isOn, $0.ssrc, $0.firstTimestamp) = (true, 3, 4_200_000) }
        bench.run(1.3)
        #expect(bench.status(1) == StreamStatus(state: .playing) && bench.state(0) == .gone)
        bench.talkers[0]!.isOn = true
        bench.run(1.3)
        #expect(bench.status(0) == StreamStatus(state: .playing, hasOwnTime: true))
        // The timeline is as good as before: when everything stalls briefly, nothing is lost.
        for slot in 0...1 {
            bench.talkers[slot]!.delay = { packet, _ in 0.2 + max(0, 15 - 0.95 * Double(packet % 1000)) }
        }
        bench.forget()
        bench.run(3)
        for slot in 0...1 {
            #expect(isUnbroken(frames(bench, slot: slot, stream: slot)) && bench.status(slot).late == 0)
        }
    }

    /// After a pause it goes on here and now. Nobody makes up for the pause.
    @Test func aPauseIsNotMadeUpFor() {
        let bench = ReceiverBench(TestTalker())
        bench.run(1.5)
        bench.talkers[0]!.isOn = false
        bench.run(4)
        bench.talkers[0]!.isOn = true
        bench.run(1)
        #expect(bench.status() == StreamStatus(state: .playing))
        #expect(bench.blocks.count < 1600 && bench.blocks.allSatisfy { $0.delay < 5_000_000 })
    }

    // MARK: A time of its own

    /// The timestamps of the second one do not fit, by so many milliseconds. Up to ten it is believed.
    /// Otherwise it gets its own time. Its packets then come 0.7 ms later than the others, so they would begin
    /// in the middle of a block.
    @Test(arguments: [9.0, -9, 11, -11, 400]) func timestampsThatDoNotFit(off: Double) {
        let hasOwnTime = abs(off) > 10
        let second = TestTalker(ssrc: 2, firstTimestamp: UInt32(bitPattern: Int32(off * 48)), sound: numbers(1))
            .with { $0.delay = { _, _ in hasOwnTime ? 0.9 : 0.2 } }
        let bench = ReceiverBench([0: TestTalker(ssrc: 1), 1: second], record: [8])
        bench.run(1.5)
        bench.forget()
        bench.run(1)
        #expect(bench.status(1) == StreamStatus(state: .playing, hasOwnTime: hasOwnTime))
        #expect(bench.receiver.fitTogether(0, 1) == !hasOwnTime)
        #expect(isUnbroken(frames(bench, slot: 1, stream: 1)))
        // Nobody waits for one with its own time.
        if hasOwnTime { #expect(bench.blocks.allSatisfy { $0.delay < 1_200_000 }) }
    }

    /// Everything of the first one suddenly comes 300 ms too late. That is probably a jam, so it is silent, but it
    /// keeps its place for five seconds and goes on there at once. If it stays this late, it gets its own time.
    @Test(arguments: [3.5, 100]) func aLongJam(length: Double) {
        let late = TestTalker(ssrc: 1).with {
            $0.delay = { _, second in (2..<2 + length).contains(second) ? 300.2 : 0.2 }
        }
        let bench = ReceiverBench([0: late, 1: TestTalker(ssrc: 2)], record: [0])
        bench.run(5.4)
        #expect(bench.state() != .playing && !bench.status().hasOwnTime)
        #expect(bench.sound(0).suffix(96_000).allSatisfy { $0 == 0 })
        bench.run(0.4)
        if length < 100 {
            #expect(bench.state() == .playing && !bench.status().hasOwnTime)
            #expect(bench.sound(0).suffix(480).contains { abs($0) > 0.4 })
        } else {
            #expect(bench.state() != .playing)
            bench.run(3)
            #expect(bench.state() == .playing && bench.status().hasOwnTime)
        }
        #expect(largestStep(bench.sound(0)) <= allowedStep(440, level: 0.5))
    }

    /// Joins a little later, so that the other one sets the timeline.
    private static let later: @Sendable (Int, Double) -> Double? = { _, second in second < 0.2 ? nil : 0.2 }

    /// Two of them fit each other, but not the first one.
    @Test func whatFitsTogetherStaysTogether() {
        let second = TestTalker(ssrc: 2, firstTimestamp: 48_000, sound: numbers(1)).with { $0.delay = Self.later }
        let third = second.with { ($0.frames, $0.ssrc) = (6, 3) }
        let bench = ReceiverBench([0: TestTalker(ssrc: 1), 1: second, 2: third], record: [8, 16])
        bench.run(1.5)
        bench.forget()
        bench.run(0.5)
        #expect(bench.status(1).hasOwnTime && bench.status(2).hasOwnTime)
        #expect(bench.receiver.fitTogether(1, 2) && !bench.receiver.fitTogether(0, 1))
        #expect(bench.sound(0, slot: 1) == bench.sound(0, slot: 2))
        #expect(isUnbroken(frames(bench, slot: 1, stream: 1)))
    }

    /// Another device with its own clock, 300 millionths too fast. After a good 50 s that is 15 ms.
    @Test func whoDriftsAwayStartsAgain() {
        let drifting = TestTalker(channels: 1, ssrc: 2, firstTimestamp: 5_000_000, ppm: 300)
            .with { $0.delay = Self.later }
        let bench = ReceiverBench(
            [0: TestTalker(channels: 1, ssrc: 1, sound: numbers(0)), 1: drifting], record: [0, 8])
        bench.run(1.5)
        bench.forget()
        bench.run(70)
        #expect(bench.state(1) == .playing)
        #expect(isUnbroken(frames(bench, slot: 0, stream: 0)) && bench.unsteadiness < 1000)
        let silent = bench.sound(0, slot: 1).count { $0 == 0 }
        #expect((40_000...60_000).contains(silent), "\(silent)")
        #expect(largestStep(bench.sound(0, slot: 1)) <= allowedStep(440, level: 0.5))
    }

    // MARK: The clock

    @Test("Section 7, case 12 in short: ten minutes with a clock 50 ppm off, no dropout", arguments: [50.0, -50])
    func tenMinutesWithAnotherClock(ppm: Double) {
        var random = SeededRandom(5)
        let jitter = (0..<997).map { _ in Double.random(in: 0...0.8, using: &random) }
        // One channel is enough, otherwise it takes forever.
        let calm = TestTalker(channels: 1, ppm: ppm).with {
            $0.delay = { packet, _ in 0.2 + jitter[packet % 997] }
            $0.sound = { _, frame in Int32(truncatingIfNeeded: frame & 0xFFFF) + 1 }
        }
        let bench = ReceiverBench([0: calm.with { $0.ssrc = 1 }, 1: calm.with { $0.ssrc = 2 }])
        bench.run(5)
        bench.forget()
        bench.run(595)
        #expect(bench.blocks.count > 594_900 && bench.blocks.allSatisfy { $0.audible == 3 })
        #expect(bench.status() == StreamStatus(state: .playing))
        // From the recording of the first frame to the block: a packet of 1 ms and the jitter. It stays so.
        let delays = bench.blocks.map { Double($0.delay) / 1e6 }
        #expect(delays.min()! > 0.9 && delays.max()! < 2.1)
        #expect(abs(delays.prefix(60_000).max()! - delays.suffix(60_000).max()!) < 0.1)
        // Never abruptly: from block to block the length changes by 300 ppm at most.
        #expect(bench.unsteadiness <= 350)
    }

    /// Everything suddenly comes 3 ms later, and after ten seconds it is quickly back to before. The time of
    /// the blocks follows only slowly.
    @Test func theWayBecomesLongerAndShorterAgain() {
        let bench = ReceiverBench(TestTalker().with {
            $0.delay = { _, second in second < 3 ? 0.2 : max(0.2, min(3.2, 3.2 - (second - 13) * 500)) }
        })
        bench.run(1.5)
        bench.forget()
        bench.run(9)
        #expect(bench.unsteadiness > 250 && bench.unsteadiness <= 350)
        bench.run(12)
        #expect(bench.unsteadiness <= 350 && bench.status() == StreamStatus(state: .playing))
    }

    // MARK: Slots

    @Test func thereAreEightSlots() {
        var talkers: [Int: TestTalker] = [:]
        for slot in 0..<8 { talkers[slot] = TestTalker(channels: 1, ssrc: UInt32(slot), sound: numbers(slot % 2)) }
        let bench = ReceiverBench(talkers, record: Set((0..<8).map { $0 * 8 }))
        bench.run(1.5)
        #expect(bench.blocks.last?.audible == 0xFF)
        let expected = frames(bench, slot: 0, stream: 0).suffix(480)
        for slot in 1..<8 { #expect(frames(bench, slot: slot, stream: slot % 2).suffix(480) == expected) }
        // What belongs nowhere changes nothing.
        for slot in [-1, 8, .max] {
            bench.receiver.expect(l24(1), in: slot)
            for i in 0..<1200 as Range<Int64> {
                bench.deliver(talkers[0]!.bytes(i * 48, UInt16(i)), in: slot)
            }
            #expect(bench.receiver.status(of: slot, at: bench.now) == StreamStatus())
            #expect(bench.receiver.talker(in: slot) == nil && bench.receiver.channels(in: slot) == 0)
            #expect(bench.receiver.takePeak(in: slot) == 0 && bench.receiver.outages(in: slot).count == 0)
            #expect(!bench.receiver.fitTogether(0, slot))
        }
        #expect(bench.status() == StreamStatus(state: .playing))
    }

    // MARK: Memory

    /// Everything that happens on a real-time thread. Slot 0: loss, a pause, a new talker, L16 instead of
    /// L24. Slot 1: undisturbed. Slot 2: L16 that must be proven, then L24. Slot 3: an unannounced payload type,
    /// and another one from the wrong address.
    @Test("Architecture: the real-time path allocates no memory")
    func neverAllocates() throws {
        var packets: [(slot: Int, source: UInt32, time: Int64, bytes: [UInt8])] = []
        let (ours, other) = (address("192.0.2.1"), address("192.0.2.9"))
        for i in 0..<6000 {
            let time = FrameTime.second + Int64(i + 1) * FrameTime.millisecond
            func add(_ slot: Int, from source: UInt32, _ talker: TestTalker) {
                let bytes = talker.bytes(Int64(i) * 48, UInt16(i))
                packets.append((slot, source, time + Int64(slot) * 1000, bytes))
            }
            if i % 50 != 7, !(2000..<2300).contains(i) {
                var talker = TestTalker(ssrc: 1)
                if i >= 2000 { (talker.ssrc, talker.firstTimestamp) = (2, 9_999_999) }
                if i >= 4500 { (talker.channels, talker.bits) = (12, 16) }
                add(0, from: ours, talker)
            }
            add(1, from: ours, TestTalker(ssrc: 3))
            let isL16 = i < 4000
            add(2, from: ours, TestTalker(channels: isL16 ? 6 : 4, ssrc: 4, bits: isL16 ? 16 : 24))
            add(3, from: ours, TestTalker(channels: 2, ssrc: 5))
            add(3, from: other, TestTalker(channels: 2, payloadType: 97, ssrc: 6))
        }
        let announced = Announcement.Stream(
            name: "", group: "239.69.10.1", port: 5004, channels: 2, rate: 48_000, format: .l24, payloadType: 96)
        let receiver = Receiver()
        let expected = [l24(8), l24(8), l16(6), ExpectedStream(announced, announcedBy: ours)!]
        for slot in 0..<4 { receiver.expect(expected[slot], in: slot) }
        var blocks = 0
        var sums = SIMD4<Float>.zero
        var states = (playing: 0, gone: 0, unreadable: 0, refused: 0, unannounced: 0)
        let allocations = AllocationCounter.count {
            for packet in packets {
                packet.bytes.withUnsafeBytes {
                    receiver.take($0, from: packet.source, in: packet.slot, arrival: packet.time)
                }
                while let block = receiver.nextBlock(at: packet.time) {
                    blocks += 1
                    for slot in 0..<4 where block.audible & 1 << UInt8(slot) != 0 {
                        sums[slot] += abs(receiver.sound(in: slot, channel: 1)[0]) + receiver.takePeak(in: slot)
                    }
                }
                switch receiver.status(of: 0, at: packet.time).state {
                case .playing: states.playing += 1
                case .gone: states.gone += 1
                case .unreadable: states.unreadable += 1
                default: break
                }
                if receiver.status(of: 2, at: packet.time).state == .unreadable { states.refused += 1 }
                if receiver.status(of: 3, at: packet.time).unannouncedPayloadType == 99 { states.unannounced += 1 }
            }
        }
        #expect(allocations == 0)
        // Otherwise this test would prove nothing.
        #expect(blocks > 4900 && sums.min() > 100 && states.playing > 7000 && states.gone > 3000)
        #expect(states.unreadable > 1000 && states.refused > 5000 && states.unannounced > 20_000)
    }
}
