// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Every channel has a fixed value of its own. In the last one it jumps every 100 ms, to measure the time.
private enum Steps {
    static let (low, high): (Int32, Int32) = (1_000_000, 3_000_000)
    static func isJumping(_ slot: Int, _ channel: Int) -> Bool { slot == 1 && channel == 7 }
    static func value(_ slot: Int, _ channel: Int) -> Int32 { Int32(100_000 * (8 * slot + channel + 1)) }
    static func sound(_ slot: Int) -> Sound {
        { channel, frame in
            guard isJumping(slot, channel) else { return value(slot, channel) }
            return frame / 4800 % 2 == 0 ? low : high
        }
    }
}

/// Checks every single sample on the real-time thread, right when it comes.
private final class CheckingSink: BlockSink, @unchecked Sendable {
    let isMeasuring = Atomic(false)
    let blocks = Atomic(0)
    let wrongSamples = Atomic(0)
    /// So often a block did not follow the one before it.
    let gaps = Atomic(0)
    private static let capacity = 1000
    private let jumps = UnsafeMutablePointer<Int64>.allocate(capacity: capacity)
    private let jumpCount = Atomic(0)
    // Only used by the thread that calls.
    private var last: Int64?
    private var wasHigh: Bool?

    deinit { jumps.deallocate() }

    func take(_ block: borrowing SoundBlock) {
        let now = HostClock.now
        guard isMeasuring.load(ordering: .relaxed) else {
            (last, wasHigh) = (nil, nil)
            return
        }
        // The timeline is moved by 300 millionths at most.
        if let last, abs(block.time - last - FrameTime.millisecond) > 400 { gaps.add(1, ordering: .relaxed) }
        last = block.time
        blocks.add(1, ordering: .relaxed)
        var wrong = 0
        for slot in 0..<2 {
            for channel in 0..<8 {
                guard let sound = block.sound(in: slot, channel: channel) else {
                    wrong += SoundBlock.frames
                    continue
                }
                for i in 0..<SoundBlock.frames {
                    let value = Int32(sound[i] * 8_388_608)
                    if !Steps.isJumping(slot, channel) {
                        wrong += value == Steps.value(slot, channel) ? 0 : 1
                    } else if value == Steps.low || value == Steps.high {
                        let isHigh = value == Steps.high
                        if let wasHigh, wasHigh != isHigh { note(now) }
                        wasHigh = isHigh
                    } else {
                        wrong += 1
                    }
                }
            }
        }
        // There is nothing else, and nobody gets the memory next to it.
        let isEmpty = block.audibleChannels(in: 2) == 0 && block.sound(in: 2, channel: 0) == nil
            && block.sound(in: 0, channel: 8) == nil && block.sound(in: 0, channel: -1) == nil
            && block.sound(in: 8, channel: 0) == nil && block.sound(in: -1, channel: 0) == nil
        if !isEmpty { wrong += 1 }
        if wrong > 0 { wrongSamples.add(wrong, ordering: .relaxed) }
    }

    private func note(_ time: Int64) {
        let i = jumpCount.load(ordering: .relaxed)
        guard i < Self.capacity else { return }
        jumps[i] = time
        jumpCount.store(i + 1, ordering: .releasing)
    }

    func jumpTimes(from first: Int) -> [Int64] {
        Array(UnsafeBufferPointer(start: jumps, count: jumpCount.load(ordering: .acquiring))[first...])
    }
    var jumpsSoFar: Int { jumpCount.load(ordering: .acquiring) }

    func startOver() {
        blocks.store(0, ordering: .relaxed)
        wrongSamples.store(0, ordering: .relaxed)
        gaps.store(0, ordering: .relaxed)
    }
}

extension LoopbackTests {
    @Suite struct WholeWayTests {
        @Test("Section 7, case 15: twenty seconds without a network clock, from the packet to the sink")
        func twentySeconds() async {
            let port = Loopback.freePort()
            let (one, two) = (Loopback.group(1), Loopback.group(2))
            let talkers = LoopbackTalkers(port: port, [
                one: TestTalker(ssrc: 1, sound: Steps.sound(0)), two: TestTalker(ssrc: 2, sound: Steps.sound(1)),
            ])
            let sink = CheckingSink()
            let receiver = StreamReceiver(
                interface: Loopback.interface, streams: [WantedStream(0, one, port), WantedStream(1, two, port)],
                sink: sink)
            let witness = Witness()
            defer { talkers.stop(); receiver.stop(); witness.stop() }
            receiver.start()
            #expect(await until { (0...1).allSatisfy { receiver.status[$0]?.stream.state == .playing } })
            await pause(1)
            var (attempts, late, first) = (0, 0.0, 0)
            repeat {
                attempts += 1
                sink.startOver()
                first = sink.jumpsSoFar
                _ = witness.takeLatest()
                sink.isMeasuring.store(true, ordering: .relaxed)
                await pause(20)
                sink.isMeasuring.store(false, ordering: .relaxed)
                late = witness.takeLatest()
                // If this computer was too busy for real-time threads, that says nothing about us.
            } while sink.gaps.load(ordering: .relaxed) > 0 && late > 2 && attempts < 3
            let blocks = sink.blocks.load(ordering: .relaxed)
            let wrong = sink.wrongSamples.load(ordering: .relaxed)
            let gaps = sink.gaps.load(ordering: .relaxed)
            let delay = Double(receiver.delay ?? 0) / 1e6
            // A jump in the sound belongs to the last packet with such a jump that went out before it.
            let sent = talkers.sent.withLock { $0.values.sorted() }
            let ways = sink.jumpTimes(from: first).compactMap { jump in
                sent.last { $0 <= jump }.map { Double(jump - $0) / 1e6 }
            }.sorted()
            let middle = ways.isEmpty ? 0 : ways[ways.count / 2]
            print("""
                Whole way over the loopback: \(blocks) blocks, \(gaps) gaps, \(wrong) wrong samples; from sending \
                to the sink \(ways.first ?? 0) to \(ways.last ?? 0) ms, middle \(middle) ms; delay shown \
                \(delay) ms; this computer was up to \(late) ms late; attempt \(attempts)
                """)
            #expect(gaps == 0 && wrong == 0 && blocks > 19_000 && ways.count > 150)
            #expect((ways.last ?? 99) < 12)
            // What it shows fits what was measured. A block begins 1 ms before its packet can go out.
            #expect(delay > 1 && abs(delay - 1 - middle) < 2)
            for slot in 0...1 {
                #expect(receiver.status[slot]?.stream == StreamStatus(state: .playing))
                #expect(receiver.status[slot]?.problem == nil && receiver.status[slot]?.outages == 0)
            }
        }
    }
}
