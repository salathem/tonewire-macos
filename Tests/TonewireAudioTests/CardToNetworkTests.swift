// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireNet

/// A card that records, a `CardToNetwork` and a sender that asks for its streams, in artificial time.
private final class SendingBench {
    let card: CardToNetwork
    let sources: [any BlockSource]
    /// How many frames the card gives at once, and how many channels every stream has.
    let frames, channels: Int
    var ppm = 0.0
    var sound: (_ channel: Int, _ time: Double) -> Double = { _, time in 0.5 * sin(2 * .pi * 1000 * time) }
    /// `false`: the card stands still.
    var cardIsOn = true
    /// `true`: the sender does not get its turn. Afterwards it asks for everything that it has missed.
    var isStuck = false
    private var missed: [Int] = []
    /// Which streams are being sent, by slot.
    var isSending: [Bool]
    /// By slot and channel, exactly as it goes out: the sender fades in whatever begins.
    private(set) var sent: [[[Float]]]
    private var fades: [Float]
    private var recorded = 0, block = 0

    init(rate: Double, cardChannels: Int = 2, frames: Int = 64, streams: Int = 1, channels: Int = 2) {
        card = CardToNetwork(rate: rate, channels: cardChannels)!
        sources = (0..<streams).map { [card] in card.source(for: $0)! }
        (self.frames, self.channels) = (frames, channels)
        isSending = Array(repeating: true, count: streams)
        sent = Array(repeating: Array(repeating: [], count: channels), count: streams)
        fades = Array(repeating: 0, count: streams)
    }

    var second: Double { Double(block) / 1000 }
    private func nanoseconds(_ time: Double) -> Int64 { FrameTime.second + Int64(time * 1e9) }
    var status: BufferStatus { card.bridge.status(at: nanoseconds(second)) }
    var delay: Double { Double(status.delay ?? 0) / 1e6 }

    func connect(_ channel: Int?, to slot: Int, _ target: Int) {
        card.connect(channel, to: NetworkChannel(slot: slot, channel: target)!)
    }

    func run(_ seconds: Double) {
        let rate = card.rate * (1 + ppm / 1e6)
        for _ in 0..<Int((seconds * 1000).rounded()) {
            block += 1
            while Double(recorded + frames) / rate <= second {
                let begin = Double(recorded) / rate
                recorded += frames
                guard cardIsOn else { continue }
                // As most cards do it: one frame after the other, with all its channels.
                let all = (0..<frames * card.channels).map {
                    Float(sound($0 % card.channels, begin + Double($0 / card.channels) / rate))
                }
                all.withUnsafeBufferPointer { all in
                    card.take(frames: frames, at: nanoseconds(begin), now: nanoseconds(second)) {
                        (all.baseAddress! + $0, card.channels)
                    }
                }
            }
            missed.append(block)
            guard !isStuck else { continue }
            for one in missed { for slot in sources.indices { ask(slot, for: one) } }
            missed = []
        }
    }

    private func ask(_ slot: Int, for block: Int) {
        guard isSending[slot] else {
            fades[slot] = 0
            for channel in 0..<channels { sent[slot][channel] += Array(repeating: 0, count: OutgoingBlock.frames) }
            return
        }
        var samples = [Float](repeating: 0, count: channels * OutgoingBlock.frames)
        let time = nanoseconds(Double(block) / 1000) - FrameTime.millisecond
        let hasSound = card.fill(&samples, channels: channels, slot: slot, at: time, now: nanoseconds(second))
        if !hasSound { fades[slot] = 0 }
        for frame in 0..<OutgoingBlock.frames {
            fades[slot] = hasSound ? min(1, fades[slot] + 1 / 240) : 0
            let level = fades[slot] * fades[slot] * (3 - 2 * fades[slot])
            for channel in 0..<channels {
                sent[slot][channel].append(samples[channel * OutgoingBlock.frames + frame] * level)
            }
        }
    }
}

@Suite struct CardToNetworkTests {
    @Test("Sections 6 and 7: every rate of a card", arguments: [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000], [
        64, 512,
    ])
    func everyRate(rate: Double, frames: Int) {
        let bench = SendingBench(rate: rate, frames: frames)
        bench.ppm = 100
        bench.connect(1, to: 0, 0)
        bench.connect(0, to: 0, 1)
        bench.sound = { channel, time in 0.5 * sin(2 * .pi * (channel == 0 ? 1000 : 12_000) * time) }
        bench.run(4)
        #expect(bench.status.dropouts == 0 && bench.status.isPlaying)
        for (channel, hertz) in [(0, 12_000.0), (1, 1000)] {
            let fit = SineFit(bench.sent[0][channel].suffix(960), near: hertz, rate: 48_000)
            #expect(fit.distance > 70 && abs(decibels(fit.level / 0.5)) < 0.1, "\(fit)")
        }
        #expect(largestStep(bench.sent[0][1]) < gentleStep(1000, level: 0.5))
        print("Card with \(Int(rate)) Hz, blocks of \(frames), to the network: delay \(bench.delay.text(2)) ms")
        // One block of the card, one of the network, the filter and the reserve.
        #expect(bench.delay < Double(frames) / rate * 1000 + 2 + 0.7 + 3.5)
    }

    /// The sender stands still, and then asks for everything that it has missed. It must all still be there,
    /// even with the longest delay.
    @Test("Section 6: the sound waits for a sender that was stuck", arguments: [
        44_100.0, 48_000, 96_000, 192_000,
    ], [3, 100])
    func waitsForTheSender(rate: Double, delay: Int64) {
        let bench = SendingBench(rate: rate, frames: 512)
        bench.card.minimumDelay = delay * FrameTime.millisecond
        bench.connect(0, to: 0, 0)
        bench.run(3)
        #expect(bench.status.isPlaying && bench.status.dropouts == 0)
        /// How many packets were asked for before, and whether nobody hears anything of it.
        func isUnbroken(after stall: Int) -> Bool {
            let (packets, dropouts) = (bench.sent[0][0].count / 48, bench.status.dropouts)
            bench.isStuck = true
            bench.run(Double(stall) / 1000)
            bench.isStuck = false
            bench.run(0.5)
            #expect(bench.sent[0][0].count / 48 == packets + stall + 500)
            let sound = bench.sent[0][0].suffix((stall + 500) * 48)
            return bench.status.dropouts == dropouts
                && largestStep(sound) < undisturbedStep(1000, level: 0.5) * 1.01
        }
        for stall in [3, 13, 27, 90, 100, 100] { #expect(isUnbroken(after: stall), "\(stall)") }
        var longest = 100
        while longest < 400, isUnbroken(after: longest + 10) { longest += 10 }
        print("""
            Card with \(Int(rate)) Hz and \(delay) ms of delay: its sound waits up to \(longest) ms \
            for a sender
            """)
        #expect(longest >= 150)
    }

    /// All eight streams bring the same sound, each in another channel. Not a single frame may differ, not
    /// even after a dropout or for a stream that began later.
    @Test("Section 6: all streams together to the frame", arguments: [44_100.0, 48_000, 96_000])
    func togetherToTheFrame(rate: Double) {
        let bench = SendingBench(rate: rate, cardChannels: 8, frames: 256, streams: 8, channels: 8)
        for slot in 0..<8 { for channel in 0..<8 { bench.connect((slot + channel) % 8, to: slot, channel) } }
        bench.sound = { _, time in 0.5 * sin(2 * .pi * 997 * time) }
        bench.isSending[5] = false
        func areTogether(_ slots: some Sequence<Int>) -> Bool {
            let first = bench.sent[0][0].suffix(4800)
            return slots.allSatisfy { slot in bench.sent[slot].allSatisfy { $0.suffix(4800) == first } }
        }
        bench.run(1)
        #expect(bench.status.isPlaying && areTogether([0, 1, 2, 3, 4, 6, 7]))
        bench.isSending[5] = true
        bench.run(0.2)
        #expect(areTogether(0..<8))
        bench.cardIsOn = false
        bench.run(0.4)
        #expect(bench.status == BufferStatus(dropouts: 1))
        bench.cardIsOn = true
        bench.run(1)
        #expect(bench.status.isPlaying && areTogether(0..<8) && bench.sent[0][0].suffix(4800).max()! > 0.49)
        for slot in 0..<8 { #expect(largestStep(bench.sent[slot][3]) < gentleStep(997, level: 0.5)) }
    }

    /// The sender fades in what begins. Together with our own fade that must not become steeper.
    @Test("Section 9: streams begin and end while the others go on") func beginsAndEnds() {
        let bench = SendingBench(rate: 48_000, streams: 3)
        for slot in 0..<3 { bench.connect(0, to: slot, 0) }
        bench.sound = { _, _ in 0.5 }
        bench.isSending = [true, false, true]
        for i in 0..<60 {
            // Also before anything plays at all.
            bench.run(0.013 + 0.001 * Double(i % 9))
            let before = bench.sent[1][0].count
            bench.isSending[1].toggle()
            bench.run(0.02)
            let after = bench.sent[1][0][before...]
            #expect(after.first! < 0.001 && largestStep(after) < 0.5 * 1.51 / 240)
        }
        #expect(bench.sent[1][0].suffix(2000).contains { abs($0 - 0.5) < 1e-3 })
        for slot in [0, 2] { #expect(largestStep(bench.sent[slot][0]) < 0.5 * 1.51 / 240) }
        #expect(bench.sent[0][0] == bench.sent[2][0] && bench.status.dropouts == 0)
    }

    /// The same source for two streams, for example once as L24 and once as L16.
    @Test func oneSourceForTwoStreams() {
        let card = CardToNetwork(rate: 48_000, channels: 1)!
        card.connect(0, to: NetworkChannel(slot: 3, channel: 0)!)
        let tone = (0..<96_000).map { Float(0.5 * sin(2 * .pi * 1000 * Double($0) / 48_000)) }
        var (one, two): ([Float], [Float]) = ([], [])
        for block in 0..<2000 {
            let time = Int64(block + 1000) * FrameTime.millisecond
            if block % 700 < 650 {
                tone.withUnsafeBufferPointer { tone in
                    card.take(frames: 48, at: time, now: time) { _ in (tone.baseAddress! + block * 48, 1) }
                }
            }
            if block % 10 == 0 { card.connect(block % 300 == 0 ? nil : 0, to: NetworkChannel(slot: 3, channel: 0)!) }
            for i in 0..<2 {
                var samples = [Float](repeating: 0, count: 48)
                let hasSound = card.fill(&samples, slot: 3, at: time, now: time)
                #expect(hasSound)
                if i == 0 { one += samples } else { two += samples }
            }
        }
        #expect(one == two && one.contains { $0 > 0.49 } && largestStep(one) < gentleStep(1000, level: 0.5))
    }

    /// The level belongs to the channel of the network, but it is measured as the card writes.
    @Test("The levels, also if nothing is being sent") func peaks() {
        let card = CardToNetwork(rate: 48_000, channels: 3)!
        func target(_ slot: Int, _ channel: Int) -> NetworkChannel { NetworkChannel(slot: slot, channel: channel)! }
        func write(_ levels: [Float], blocks: Int = 1000) {
            for _ in 0..<blocks {
                levels.withUnsafeBufferPointer { levels in
                    card.take(frames: 1, at: 0, now: FrameTime.second) { (levels.baseAddress! + $0, 1) }
                }
            }
        }
        card.connect(2, to: target(0, 0))
        card.connect(2, to: target(7, 7))
        card.connect(1, to: target(1, 0))
        // Nobody asks for it, so after a while there is no room any more.
        write([0.1, -0.7, 0.3], blocks: 30_000)
        write([0.1, -0.2, 0.4])
        #expect(card.takePeak(of: target(0, 0)) == 0.4 && card.takePeak(of: target(0, 0)) == 0)
        #expect(card.takePeak(of: target(1, 0)) == 0.7 && card.takePeak(of: target(2, 0)) == 0)
        write([0.1, 0.2, 0.3])
        // Each of them has its own memory of when somebody last asked.
        #expect(card.takePeak(of: target(7, 7)) == 0.4 && card.takePeak(of: target(0, 0)) == 0.3)
        card.connect(nil, to: target(0, 0))
        write([1, 1, 1])
        #expect(card.takePeak(of: target(0, 0)) == 0 && card.takePeak(of: target(1, 0)) == 1)
        #expect(!card.status.isPlaying)
    }

    @Test func thereAreEightSources() {
        let card = CardToNetwork(rate: 48_000, channels: 2)!
        #expect((0..<8).allSatisfy { card.source(for: $0) != nil })
        #expect(card.source(for: 8) == nil && card.source(for: -1) == nil)
    }
}
