// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Synchronization
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Checks every single sample of two streams on the real-time thread: slot 0 is L24 with 8 channels, slot 1 is
/// L16 with 2. Every frame has a number of its own, and every channel too.
private final class NumberSink: BlockSink, @unchecked Sendable {
    let isMeasuring = Atomic(false)
    let blocks = Atomic(0)
    let wrongSamples = Atomic(0)
    /// So often a block did not follow the one before it.
    let gaps = Atomic(0)
    // Only used by the thread that calls. The frame that should come next, per slot. -1: any.
    private var next: (Int64, Int64) = (-1, -1)

    func take(_ block: borrowing SoundBlock) {
        guard isMeasuring.load(ordering: .relaxed) else {
            next = (-1, -1)
            return
        }
        blocks.add(1, ordering: .relaxed)
        next.0 = check(block, 0, channels: 8, next.0, round: 1 << 18) { value, channel in
            frame(in: value, channel: channel)
        }
        next.1 = check(block, 1, channels: 2, next.1, round: 1 << 12) { value, channel in
            frame16(in: value, channel: channel)
        }
    }

    private func check(
        _ block: borrowing SoundBlock, _ slot: Int, channels: Int, _ next: Int64, round: Int64,
        _ number: (Float, Int) -> Int64
    ) -> Int64 {
        guard block.audibleChannels(in: slot) == channels, let first = block.sound(in: slot, channel: 0) else {
            wrongSamples.add(channels * SoundBlock.frames, ordering: .relaxed)
            return -1
        }
        let begin = number(first[0], 0)
        if next >= 0, begin != next { gaps.add(1, ordering: .relaxed) }
        var wrong = 0
        for channel in 0..<channels {
            guard let sound = block.sound(in: slot, channel: channel) else { continue }
            for i in 0..<SoundBlock.frames {
                wrong += number(sound[i], channel) == (begin + Int64(i)) % round ? 0 : 1
            }
        }
        if wrong > 0 { wrongSamples.add(wrong, ordering: .relaxed) }
        return begin < 0 ? -1 : (begin + Int64(SoundBlock.frames)) % round
    }

    func startOver() {
        blocks.store(0, ordering: .relaxed)
        wrongSamples.store(0, ordering: .relaxed)
        gaps.store(0, ordering: .relaxed)
    }
}

/// More work than this computer has cores.
private final class Load: Sendable {
    private let isClosing = Atomic(false)

    init() {
        for _ in 0..<2 * ProcessInfo.processInfo.activeProcessorCount {
            let thread = Thread { [self] in while !isClosing.load(ordering: .relaxed) {} }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
}

extension LoopbackTests {
    @Suite struct SendingWholeWayTests {
        @Test("Sections 2 to 6: twenty seconds from the source over the network to the sink, every single sample")
        func twentySeconds() async throws {
            let port = Loopback.freePort()
            let speaker = Speaker()
            let finder = StreamFinder(StreamFinder.Source(
                interface: Loopback.interface, port: speaker.announcementPort))
            let found = Mutex<[AnnouncementList.Entry]>([])
            defer { speaker.sender.stop(); finder.stop() }
            finder.start { report in found.withLock { $0 = report.streams } }
            speaker.sender.begin(
                .test(Loopback.audioGroup(1), port, id: 1, name: "A", channels: 8), from: TestSource(numbers()))
            speaker.sender.begin(
                .test(Loopback.audioGroup(2), port, id: 2, name: "B", format: .l16), from: TestSource(numbers16))

            // Nobody enters anything by hand: what the finder finds is what the receiver gets.
            #expect(await until { found.withLock { $0.map(\.stream.name) } == ["A", "B"] })
            let wanted = try found.withLock { streams in
                try streams.enumerated().map { try #require(WantedStream(slot: $0.offset, $0.element)) }
            }
            let sink = NumberSink()
            let receiver = StreamReceiver(interface: Loopback.interface, streams: wanted, sink: sink)
            let witness = Witness()
            defer { receiver.stop(); witness.stop() }
            receiver.start()
            #expect(await until { (0...1).allSatisfy { receiver.status[$0]?.stream.state == .playing } })
            await pause(1)
            var (attempts, late, lateness) = (0, 0.0, 0.0)
            func isGood() -> Bool {
                sink.gaps.load(ordering: .relaxed) == 0 && sink.wrongSamples.load(ordering: .relaxed) == 0
                    && lateness < 1
            }
            func worst() -> Double { Double(speaker.sender.status.values.map(\.lateness).max() ?? .max) / 1e6 }
            repeat {
                attempts += 1
                sink.startOver()
                _ = (worst(), witness.takeLatest())
                sink.isMeasuring.store(true, ordering: .relaxed)
                await pause(20)
                sink.isMeasuring.store(false, ordering: .relaxed)
                (lateness, late) = (worst(), witness.takeLatest())
                // If this computer was too busy for real-time threads, that says nothing about us.
            } while !isGood() && late > 1 && attempts < 3
            let blocks = sink.blocks.load(ordering: .relaxed)
            let wrong = sink.wrongSamples.load(ordering: .relaxed)
            let gaps = sink.gaps.load(ordering: .relaxed)
            let delay = Double(receiver.delay ?? 0) / 1e6
            // And with far too much work next to it.
            let load = Load()
            await pause(4)
            load.stop()
            let underLoad = worst()
            print("""
                From the source to the sink: \(blocks) blocks, \(gaps) gaps, \(wrong) wrong samples; latest packet \
                \(lateness) ms, under load \(underLoad) ms; delay shown \(delay) ms; this computer was up to \(late) \
                ms late; attempt \(attempts)
                """)
            #expect(gaps == 0 && wrong == 0 && blocks > 19_000)
            #expect(lateness > 0 && lateness < 1)
            for slot in 0...1 {
                #expect(receiver.status[slot]?.problem == nil && receiver.status[slot]?.stream.lost == 0)
            }
            speaker.sender.stop()
            #expect(await until { found.withLock(\.isEmpty) })
        }
    }
}
