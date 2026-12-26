// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireNet

/// Whatever a card or a program says: silence or `nil`, and never a crash, a click or a wrong number.
@Suite struct SafetyTests {
    // MARK: - No numbers

    @Test("Section 9: what is no number becomes silence, only in its own channel", arguments: [
        Float.nan, .signalingNaN, .infinity, -.infinity, .greatestFiniteMagnitude, -.greatestFiniteMagnitude,
    ], [(48_000.0, 48_000.0), (44_100, 96_000), (192_000, 48_000)])
    func noNumbers(_ nonsense: Float, _ rates: (from: Double, to: Double)) {
        let bench = TwoClocks(from: rates.from, channels: 3, to: rates.to, connect: [0, 1, 2])
        // Once a single sample, then for a while, and once from the beginning.
        bench.sound = { channel, time in
            let isBad = channel == 1 && (abs(time - 1) < 0.6 / rates.from || (time > 1.5 && time < 1.6))
                || channel == 2 && time < 0.5
            return isBad ? Double(nonsense) : 0.5 * sin(2 * .pi * 1000 * time)
        }
        bench.run(2.5)
        #expect(bench.status.dropouts == 0 && bench.heard.allSatisfy { $0.allSatisfy(\.isFinite) })
        let gentle = gentleStep(1000, level: 0.5, rate: rates.to)
        for output in 0..<3 {
            #expect(largestStep(bench.heard[output]) < gentle, "Output \(output)")
            #expect(SineFit(bench.after(2.4, output), near: 1000, rate: rates.to).distance > 70)
        }
        // It really was silent then, and the one next to it did not notice.
        #expect(bench.after(1.53, 1).prefix(1000).allSatisfy { $0 == 0 })
        #expect(largestStep(bench.after(0.5)) < Float(0.5 * 2 * sin(.pi * 1000 / rates.to) * 1.002))
    }

    /// Even a single wrong sample does not leave a hole of one sample behind.
    @Test("Section 9: a single wrong number") func oneWrongNumber() {
        let bench = TwoClocks(from: 48_000, connect: [0])
        bench.sound = { _, time in abs(time - 1) < 0.4 / 48_000 ? .nan : 0.5 }
        bench.run(1.5)
        let sound = bench.after(0.9)
        #expect(sound.min()! < 0.01 && sound.min()! > -0.01 && abs(sound.last! - 0.5) < 1e-3)
        #expect(largestStep(sound) < 0.5 * 1.51 / 240 && bench.status.dropouts == 0)
        // It takes 10 ms, and what was missing before is not much more than one block.
        #expect(sound.count { $0 < 0.499 } < 480 + 2 * 64)
    }

    /// A program may bring more than full level. Whoever plays it must limit it.
    @Test("What is too loud stays as it is") func louderThanFull() {
        let bench = TwoClocks(from: 44_100)
        bench.sound = { _, time in 40 * sin(2 * .pi * 1000 * time) }
        bench.run(1)
        let fit = SineFit(bench.after(0.8), near: 1000, rate: 48_000)
        #expect(fit.distance > 70 && abs(fit.level - 40) < 0.01)
    }

    /// The card gives no samples for a channel, or no room for it.
    @Test func channelsThatAreLeftOut() {
        let card = CardToNetwork(rate: 48_000, channels: 2)!
        for channel in 0..<2 { card.connect(channel, to: NetworkChannel(slot: 0, channel: channel)!) }
        let half = [Float](repeating: 0.5, count: 64)
        var sent: [[Float]] = [[], []]
        for block in 0..<3000 {
            let time = Int64(block + 1000) * FrameTime.millisecond
            half.withUnsafeBufferPointer { half in
                card.take(frames: 48, at: time, now: time) { channel in
                    channel == 1 && block % 100 < 20 ? nil : (half.baseAddress!, 1)
                }
            }
            var samples = [Float](repeating: 0, count: 96)
            _ = card.fill(&samples, channels: 2, at: time, now: time)
            for channel in 0..<2 { sent[channel] += samples[channel * 48..<channel * 48 + 48] }
        }
        #expect(sent[0].suffix(100_000).allSatisfy { abs($0 - 0.5) < 1e-4 })
        #expect(largestStep(sent[1]) < 0.5 * 1.51 / 240 && sent[1].suffix(9600).contains(0))
        #expect(sent[1].suffix(9600).contains { abs($0 - 0.5) < 1e-4 })
    }

    /// The card does not ask for one of its channels for a while.
    @Test func outputNotAsked() {
        let bridge = ClockBridge(from: 48_000, channels: 1, to: 96_000)!
        for output in 0..<2 { bridge.patch.connect(0, to: output) }
        let half = [Float](repeating: 0.5, count: 48)
        var samples = [Float](repeating: 0, count: 96)
        var heard: [[Float]] = [[], []]
        for block in 0..<2000 {
            let time = Int64(block + 1000) * FrameTime.millisecond
            #expect(bridge.ring.begin(frames: 48, time: time, now: time))
            bridge.ring.write(0, from: half, stride: 1)
            bridge.ring.end()
            #expect(bridge.beginReading())
            bridge.find(frames: 96, at: time, now: time)
            for output in 0..<2 where output == 0 || !(1000..<1010).contains(block) {
                bridge.read(output, into: &samples, stride: 1)
                heard[output] += samples
            }
            bridge.endReading()
        }
        #expect(heard[0].suffix(100_000).allSatisfy { abs($0 - 0.5) < 1e-4 })
        // Nobody knows what the card played there instead. After that it begins from silence.
        let (before, after) = (heard[1][..<96_000], heard[1][96_000...])
        #expect(abs(before.last! - 0.5) < 1e-4 && abs(after.first!) < 1e-4 && abs(after.last! - 0.5) < 1e-4)
        #expect(largestStep(before) < 0.5 * 1.51 / 480 && largestStep(after) < 0.5 * 1.51 / 480)
    }

    // MARK: - Nonsense

    @Test func whatCannotBeMade() {
        for rate in [0, -48_000, 7999, 44_099, 192_001, Double.nan, .infinity, -Double.infinity] {
            #expect(NetworkToCard(rate: rate, channels: 2) == nil && CardToNetwork(rate: rate, channels: 2) == nil)
        }
        for channels in [0, -1, 129, 200, .max, .min] {
            #expect(NetworkToCard(rate: 48_000, channels: channels) == nil)
            #expect(CardToNetwork(rate: 48_000, channels: channels) == nil)
        }
        for rate in [44_100.0, 192_000] {
            #expect(NetworkToCard(rate: rate, channels: 128) != nil)
            #expect(CardToNetwork(rate: rate, channels: 128) != nil)
        }
        #expect(ClockBridge(from: 7999, channels: 1, to: 48_000) == nil)
        #expect(ClockBridge(from: 48_000, channels: 1, to: 192_001) == nil)
    }

    /// All the room that the card gives is filled, whatever it says, and nothing next to it.
    @Test func allRoomIsFilled() {
        let card = NetworkToCard(rate: 48_000, channels: 3)!
        for frames in [1, 7, 512, 4096, 4097, 20_000] {
            for time in [Int64.min, -1, 0, 1, FrameTime.second, .max] {
                var room = [Float](repeating: 9, count: frames * 4 + 4)
                room.withUnsafeMutableBufferPointer { room in
                    card.render(frames: frames, at: time) { (room.baseAddress! + 1 + $0, 4) }
                }
                #expect(room.enumerated().allSatisfy { i, value in
                    value == (i == 0 || i > frames * 4 || (i - 1) % 4 == 3 ? 9 : 0)
                })
            }
        }
        // Nothing to do, and no room at all.
        for frames in [0, -1, Int.min] { card.render(frames: frames, at: 5) { _ in fatalError("Nobody may ask") } }
        card.render(frames: Int.max, at: 5) { _ in nil }
        var one: Float = 9
        withUnsafeMutablePointer(to: &one) { one in
            for stride in [0, -1, Int.min] { card.render(frames: 64, at: 5) { _ in (one, stride) } }
        }
        #expect(one == 9)
    }

    @Test func blocksThatAreNone() {
        let card = CardToNetwork(rate: 48_000, channels: 2)!
        var asked = 0
        for frames in [0, -1, 4097, Int.max, Int.min] {
            card.take(frames: frames, at: 5) { _ in
                asked += 1
                return nil
            }
        }
        #expect(asked == 0)
        let one: [Float] = [0.5]
        one.withUnsafeBufferPointer { one in
            for stride in [0, -1, Int.min] { card.take(frames: 64, at: 5) { _ in (one.baseAddress!, stride) } }
        }
        // In the wrong order nothing happens.
        let ring = card.bridge.ring
        ring.end()
        ring.write(0, from: one, stride: 1)
        #expect(ring.begin(frames: 1, time: 0, now: 1))
        for channel in [-1, 2, 200, Int.max] {
            ring.write(channel, from: one, stride: 1)
            ring.writeSilence(channel)
        }
        ring.end()
        #expect(card.bridge.beginReading())
        card.bridge.find(frames: 1, at: 0, now: 1)
        var sample: Float = 9
        for output in [-1, 128, Int.max] {
            sample = 9
            card.bridge.read(output, into: &sample, stride: 1)
            #expect(sample == 0)
        }
        card.bridge.endReading()
    }

    /// Times that jump anywhere, blocks of any size, from both sides at once. Whatever comes out is no louder than
    /// what went in, and afterwards it plays again as if nothing had happened.
    @Test(arguments: 1...20) func anythingAtAll(round: Int) {
        var random = SeededRandom(UInt64(round))
        let any = Double.random(in: NetworkToCard.rates, using: &random)
        let rate = [44_100, 48_000, 96_000, 192_000, any].randomElement(using: &random)!
        let bridge = Bool.random(using: &random)
            ? ClockBridge(from: rate, channels: 2, to: 48_000)! : ClockBridge(from: 48_000, channels: 2, to: rate)!
        bridge.patch.connect(0, to: 0)
        bridge.patch.connect(1, to: 1)
        let sound = [Float](repeating: 0.5, count: 4096)
        var target = [Float](repeating: 0, count: 5000)
        let (writerRate, readerRate) = (bridge.ring.rate, writerIsCard(bridge, rate) ? 48_000 : rate)
        func time(_ usual: Int64) -> Int64 {
            switch Int.random(in: 0..<20, using: &random) {
            case 0: Int64.random(in: .min ... .max, using: &random)
            case 1: [0, -1, 1, .max, .min].randomElement(using: &random)!
            case 2: usual &+ Int64.random(in: -600_000_000...600_000_000, using: &random)
            case 3: usual &+ Int64.random(in: -5_000_000...5_000_000, using: &random)
            default: usual
            }
        }
        var (written, read) = (FrameTime.second, FrameTime.second)
        for _ in 0..<20_000 {
            if written <= read {
                let frames = Int.random(in: 0..<50, using: &random) == 0
                    ? Int.random(in: -5...5000, using: &random) : Int.random(in: 1...300, using: &random)
                if bridge.ring.begin(frames: frames, time: time(written), now: written) {
                    if Bool.random(using: &random) { bridge.ring.write(0, from: sound, stride: 1) }
                    bridge.ring.write(1, from: sound, stride: 1)
                    bridge.ring.end()
                }
                written += Int64(Double(max(1, frames)) / writerRate * 1e9)
            } else {
                let frames = Int.random(in: 0..<50, using: &random) == 0
                    ? Int.random(in: -5...5000, using: &random) : Int.random(in: 1...300, using: &random)
                #expect(bridge.beginReading())
                bridge.find(frames: frames, at: time(read), now: read)
                for output in 0..<2 {
                    bridge.read(output, into: &target, stride: 1)
                    #expect(target[..<max(0, frames)].allSatisfy { $0 >= -0.05 && $0 <= 0.55 })
                }
                bridge.endReading()
                read += Int64(Double(max(1, frames)) / readerRate * 1e9)
                if Int.random(in: 0..<100, using: &random) == 0 {
                    bridge.minimumDelay = Int64.random(in: 0...200_000_000, using: &random)
                }
            }
        }
        bridge.minimumDelay = 0
        let end = max(written, read) + 3 * FrameTime.second
        (written, read) = (max(written, read), max(written, read))
        while read < end {
            if written <= read {
                #expect(bridge.ring.begin(frames: 64, time: written, now: written))
                for channel in 0..<2 { bridge.ring.write(channel, from: sound, stride: 1) }
                bridge.ring.end()
                written += Int64(64 / writerRate * 1e9)
            } else {
                #expect(bridge.beginReading())
                bridge.find(frames: 64, at: read, now: read)
                for output in 0..<2 { bridge.read(output, into: &target, stride: 1) }
                bridge.endReading()
                read += Int64(64 / readerRate * 1e9)
            }
        }
        #expect(bridge.status(at: read).isPlaying && target[..<64].allSatisfy { abs($0 - 0.5) < 1e-3 })
    }

    private func writerIsCard(_ bridge: ClockBridge, _ rate: Double) -> Bool { bridge.ring.rate == rate }

    // MARK: - Twice at the same time

    /// Whoever comes while somebody else is inside gets silence, and the one inside does not notice.
    @Test("Architecture: the same side twice at the same time") func twiceAtTheSameTime() {
        let bridge = CardToNetwork(rate: 48_000, channels: 1)!
        let card = NetworkToCard(rate: 48_000, channels: 1)!
        card.connect(NetworkChannel(slot: 0, channel: 0), to: 0)
        bridge.connect(0, to: NetworkChannel(slot: 0, channel: 0)!)
        let (half, full) = ([Float](repeating: 0.5, count: 48), [Float](repeating: 1, count: 48))
        let network = ReceiverBench([0: TestTalker(channels: 1, sound: { _, _ in 4_194_304 })])
        network.onBlock = { [unowned network] in card.take(SoundBlock($0, of: network.receiver), now: network.now) }
        var (heard, sent): ([Float], [Float]) = ([], [])
        for _ in 0..<3000 {
            network.run(0.001)
            let time = network.now
            half.withUnsafeBufferPointer { half in
                bridge.take(frames: 48, at: time, now: time) { _ in
                    full.withUnsafeBufferPointer { full in
                        bridge.take(frames: 48, at: time, now: time) { _ in (full.baseAddress!, 1) }
                    }
                    return (half.baseAddress!, 1)
                }
            }
            var samples = [Float](repeating: 9, count: 48)
            var others = [Float](repeating: 9, count: 48)
            samples.withUnsafeMutableBufferPointer { samples in
                card.render(frames: 48, at: time - FrameTime.millisecond, now: time) { _ in
                    others.withUnsafeMutableBufferPointer { others in
                        card.render(frames: 48, at: time, now: time) { _ in (others.baseAddress!, 1) }
                    }
                    return (samples.baseAddress!, 1)
                }
            }
            #expect(others.allSatisfy { $0 == 0 })
            heard += samples
            // Two senders with sources from the same card, exactly at the same time.
            #expect(bridge.bridge.beginReading())
            let second = bridge.fill(&others, at: time, now: time)
            bridge.bridge.endReading()
            samples = [Float](repeating: 0, count: 48)
            let first = bridge.fill(&samples, at: time, now: time)
            #expect(first && !second && others.allSatisfy { $0 == 0 })
            sent += samples
        }
        for sound in [heard, sent] {
            #expect(sound.suffix(40_000).allSatisfy { abs($0 - 0.5) < 1e-3 } && largestStep(sound) < 0.5 * 1.51 / 240)
        }
    }

    // MARK: - Another rate

    /// The card now has another rate, and there is a new one for it. The old one is still called for a while.
    @Test func anotherRate() {
        let network = ReceiverBench([0: TestTalker(channels: 1)])
        var card = NetworkToCard(rate: 48_000, channels: 1)!
        card.connect(NetworkChannel(slot: 0, channel: 0), to: 0)
        network.onBlock = { [unowned network] in card.take(SoundBlock($0, of: network.receiver), now: network.now) }
        var samples = [Float](repeating: 0, count: 1024)
        func render(_ card: NetworkToCard, _ frames: Int, _ seconds: Double) {
            for _ in 0..<Int(seconds * card.rate) / frames {
                network.run(Double(frames) / card.rate)
                samples.withUnsafeMutableBufferPointer { samples in
                    card.render(frames: frames, at: network.now, now: network.now) { _ in (samples.baseAddress!, 1) }
                }
            }
        }
        render(card, 512, 2)
        #expect(samples[..<512].contains { abs($0) > 0.4 })
        let old = card
        card = NetworkToCard(rate: 96_000, channels: 1)!
        card.connect(NetworkChannel(slot: 0, channel: 0), to: 0)
        // The thread of the card has not noticed it yet: the last sound fades out, and then it is silent.
        render(old, 1024, 0.5)
        #expect(samples.allSatisfy { $0 == 0 } && !old.bridge.status(at: network.now).isPlaying)
        render(card, 512, 1)
        #expect(samples[..<512].contains { abs($0) > 0.4 } && card.bridge.status(at: network.now).isPlaying)
        // The same for the other direction: a source of the old one is asked after the last block.
        var other = CardToNetwork(rate: 48_000, channels: 1)
        let source = other!.source(for: 0)!
        other = nil
        let hasSound = source.fill(&samples, at: network.now)
        #expect(hasSound && samples[..<48].allSatisfy { $0 == 0 })
    }

    // MARK: - The example in the README

    /// How most programs will call it. The buffers are only memory, no card is opened.
    @Test("The buffers of Core Audio, together or one by one", arguments: [[4], [1, 1, 1, 1], [2, 2], [1, 3]])
    func buffersOfCoreAudio(_ layout: [Int]) {
        let frames = 256
        let talker = TestTalker(channels: 4, sound: { channel, _ in Int32(channel + 1) * 1_000_003 })
        let network = ReceiverBench([0: talker])
        let fromNetwork = NetworkToCard(rate: 48_000, channels: 4)!
        let toNetwork = CardToNetwork(rate: 48_000, channels: 4)!
        for channel in 0..<4 {
            fromNetwork.connect(NetworkChannel(slot: 0, channel: channel), to: channel)
            toNetwork.connect(channel, to: NetworkChannel(slot: 0, channel: channel)!)
        }
        network.onBlock = { [unowned network] in
            fromNetwork.take(SoundBlock($0, of: network.receiver), now: network.now)
        }
        let buffers = AudioBufferList.allocate(maximumBuffers: layout.count)
        defer {
            for buffer in buffers { buffer.mData?.deallocate() }
            free(buffers.unsafeMutablePointer)
        }
        for (i, channels) in layout.enumerated() {
            let size = frames * channels * MemoryLayout<Float>.size
            buffers[i] = AudioBuffer(
                mNumberChannels: UInt32(channels), mDataByteSize: UInt32(size),
                mData: .allocate(byteCount: size, alignment: 16))
        }
        var sent = [Float](repeating: 0, count: 4 * 48)
        func isRight(_ sample: Float, _ channel: Int) -> Bool {
            abs(sample - Float(channel + 1) * 1_000_003 / 8_388_608) < 1e-3
        }
        for _ in 0..<600 {
            network.run(Double(frames) / 48_000)
            let time = network.now
            fromNetwork.render(frames: frames, at: time, now: time) { channel in samples(of: channel, in: buffers) }
            toNetwork.take(frames: frames, at: time, now: time) { channel in
                samples(of: channel, in: buffers).map { (UnsafePointer($0.samples), $0.stride) }
            }
        }
        for channel in 0..<4 {
            let (sound, stride) = samples(of: channel, in: buffers)!
            #expect((0..<frames).allSatisfy { isRight(sound[$0 * stride], channel) })
        }
        #expect(samples(of: 4, in: buffers) == nil)
        for i in 0..<600 {
            let time = network.now + Int64(i) * FrameTime.millisecond
            if i % 5 == 0 {
                toNetwork.take(frames: 240, at: time, now: time) { channel in
                    samples(of: channel, in: buffers).map { (UnsafePointer($0.samples), $0.stride) }
                }
            }
            _ = toNetwork.fill(&sent, channels: 4, at: time, now: time)
        }
        for channel in 0..<4 { #expect(isRight(sent[channel * 48 + 47], channel)) }
    }
}

/// Finds one channel in the buffers of Core Audio. Some cards give all channels in one buffer, others each of them
/// in its own. This is the example from the README.
private func samples(
    of channel: Int, in buffers: UnsafeMutableAudioBufferListPointer
) -> (samples: UnsafeMutablePointer<Float>, stride: Int)? {
    var first = 0
    for buffer in buffers {
        let count = Int(buffer.mNumberChannels)
        if channel < first + count {
            return buffer.mData.map { ($0.assumingMemoryBound(to: Float.self) + channel - first, count) }
        }
        first += count
    }
    return nil
}
