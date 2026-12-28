// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Foundation
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireCore
@testable import TonewireNet

private func channel(_ slot: Int, _ channel: Int) -> NetworkChannel {
    NetworkChannel(slot: slot, channel: channel)!
}

/// Everything between eight streams and a card, in artificial time: the threads of the network take turns
/// with the thread of the card. No card is opened.
private final class Bench {
    /// What a channel sounds like. The same every time, so nobody can mistake one for another.
    typealias Sound = (_ source: CuePlayer.Source, _ channel: NetworkChannel, _ frame: Int) -> Float

    /// So many ticks have passed for the sign of life.
    private final class Ticks: Sendable { let count = Atomic<UInt64>(1_000_000_000) }

    private let ticks = Ticks()
    let wishes: CueWishes
    private let feeds = (0..<CueWishes.feeds).map { _ in CueFeed() }
    let voice: CueVoice
    /// On which timeline the receiver puts each slot, and how each timeline runs: its first block comes so
    /// many milliseconds later, and it is faster by so many millionths. Number 0 is what is sent.
    var timelines = [Int](repeating: 0, count: 8)
    var paces: [(later: Double, millionths: Double)]
    private var blocks: [Int]
    private let buffers: CardBuffers
    private let sound: Sound
    private let rate: Double
    /// When the next block of each side is due.
    private(set) var now = 5_000 * FrameTime.second
    private var nextCard: Double
    /// Of the first two channels.
    private(set) var left: [Float] = []
    private(set) var right: [Float] = []
    /// The highest level in all the others.
    private(set) var others: Float = 0

    init(
        rate: Double = 48_000, frames: Int = 256, channels: Int = 2, isInterleaved: Bool = true,
        _ sound: @escaping Sound
    ) {
        paces = Array(repeating: (0, 0), count: CueWishes.feeds)
        blocks = Array(repeating: 0, count: CueWishes.feeds)
        wishes = CueWishes { [ticks] in ticks.count.load(ordering: .relaxed) }
        voice = CueVoice(rate: rate, wishes, feeds)!
        buffers = CardBuffers(channels: channels, frames: frames, isInterleaved: isInterleaved)
        (self.sound, self.rate, nextCard) = (sound, rate, Double(5_000 * FrameTime.second))
        wishes.isListening.store(true, ordering: .relaxed)
    }

    /// Time goes on, but nobody says that he is still there.
    func pass(_ seconds: Double) {
        ticks.count.add(HostClock.ticks(at: Int64(seconds * 1e9)), ordering: .relaxed)
    }

    func press(_ source: CuePlayer.Source, _ channel: NetworkChannel) {
        wishes.press(CueWishes.number(source, channel))
    }

    func forget() { (left, right, others) = ([], [], 0) }

    /// What the taps do, for one millisecond.
    private func network() {
        let number = wishes.tapped.load(ordering: .relaxed)
        let tapped = CueWishes.meaning(of: number)
        for feed in feeds.indices {
            let isHere = switch tapped?.source {
            case .sent: feed == 0
            case .received: feed == 1 + timelines[tapped!.channel.slot]
            case nil: false
            }
            let length = 1e6 / (1 + paces[feed].millionths / 1e6)
            while true {
                let since = paces[feed].later * 1e6 + Double(blocks[feed]) * length
                let begin = Double(5_000 * FrameTime.second) + since
                guard begin + length <= Double(now) else { break }
                if isHere, let tapped {
                    let first = blocks[feed] * CueFeed.frames
                    let samples = (first..<first + CueFeed.frames).map {
                        sound(tapped.source, tapped.channel, $0)
                    }
                    feeds[feed].note(at: Int64(begin), samples)
                    wishes.answer(number, into: feed)
                } else {
                    feeds[feed].note(at: Int64(begin), nil)
                }
                blocks[feed] += 1
            }
        }
    }

    func run(_ seconds: Double, keepsAlive: Bool = true) {
        let length = Double(buffers.frames) / rate * 1e9
        for _ in 0..<Int(seconds * 1000) {
            now += FrameTime.millisecond
            network()
            pass(0.001)
            if keepsAlive { wishes.keepAlive() }
            while nextCard <= Double(now) {
                buffers.silence()
                voice.play(buffers.list, at: Int64(nextCard + length), now: now)
                nextCard += length
                for i in 0..<buffers.frames {
                    left.append(buffers.sample(i, 0))
                    right.append(buffers.channels > 1 ? buffers.sample(i, 1) : 0)
                    for k in stride(from: 2, to: buffers.channels, by: 1) {
                        others = max(others, abs(buffers.sample(i, k)))
                    }
                }
            }
        }
    }
}

/// SPEC section 9: listening to a single channel. In artificial time, and only with cards that do not exist.
@Suite struct CueSoundTests {
    /// Every channel has its own height.
    private static func height(_ source: CuePlayer.Source, _ channel: NetworkChannel) -> Float {
        Float(CueWishes.number(source, channel)) / 256
    }

    /// Only its taps are used here, and the test itself takes the place of the card. So it must not have
    /// chosen one: if a test takes longer than two seconds, it would open that card, and then two would share
    /// the sound.
    private func tapsOnly(_ wishes: CueWishes) -> CuePlayer {
        CuePlayer(uid: nil, PretendedDevices([:]), wishes: wishes)
    }

    @Test("Every one of the 128 channels is heard in both outputs, and nowhere else") func everyChannel() {
        let bench = Bench(channels: 6) { source, channel, _ in Self.height(source, channel) }
        bench.run(1)
        #expect(bench.left.allSatisfy { $0 == 0 })
        for source in [CuePlayer.Source.sent, .received] {
            for index in 0..<NetworkChannel.count {
                let one = NetworkChannel(index)!
                bench.press(source, one)
                bench.run(0.12)
                bench.forget()
                bench.run(0.02)
                let expected = Self.height(source, one) * 0.1
                #expect(bench.left.allSatisfy { abs($0 - expected) < 1e-5 }, "\(source) \(index)")
                #expect(bench.left == bench.right && bench.others == 0)
                #expect(bench.wishes.heard.load(ordering: .relaxed) == CueWishes.number(source, one))
            }
        }
        #expect(CueWishes.meaning(of: 0) == nil && CueWishes.meaning(of: 129) == nil)
    }

    @Test("Begins and ends within the fade, and is silent otherwise") func fades() {
        let bench = Bench(frames: 64) { _, _, _ in 0.5 }
        bench.volume(0)
        bench.run(1)
        bench.forget()
        bench.press(.sent, channel(0, 0))
        bench.run(0.1)
        let begin = bench.left.firstIndex { $0 != 0 } ?? 0
        let open = bench.left.firstIndex { abs($0 - 0.5) < 1e-4 } ?? 0
        // It is heard soon, and takes 20 ms until it is open.
        #expect(begin < 48 * 30 && (900...1000).contains(open - begin), "\(begin) \(open)")
        #expect(largestStep([0] + bench.left) <= 0.5 * 1.5 / 960 * 1.01)
        bench.wishes.release()
        bench.forget()
        bench.run(0.1)
        let end = (bench.left.lastIndex { $0 != 0 } ?? 0)
        #expect(end < 48 * 24 && largestStep([0.5] + bench.left) <= 0.5 * 1.5 / 960 * 1.01, "\(end)")
        bench.forget()
        bench.run(1)
        #expect(bench.left.allSatisfy { $0 == 0 })
        // Somebody presses before the card has run at all. Then it takes a little longer, but fades in all
        // the same.
        let early = Bench { _, _, _ in 0.5 }
        early.volume(0)
        early.press(.sent, channel(0, 0))
        early.run(1)
        #expect(early.left.last == 0.5 && largestStep(early.left) <= 0.5 * 1.5 / 960 * 1.01)
        // The bridge first measures for a quarter of a second how regularly the blocks come.
        let first = early.left.firstIndex { $0 != 0 } ?? .max
        #expect(first < 48 * 350)
        print("""
            The first sound comes \((Double(first) / 48).text()) ms after a card has begun, and later \
            \((Double(begin) / 48).text()) ms after somebody has pressed
            """)
    }

    /// Somebody plays with the buttons as fast as he can. Every channel is a sine at another height, so
    /// whatever sticks together wrongly shows.
    @Test("Never clicks, whatever anybody presses", arguments: [
        (44_100.0, 512), (48_000, 64), (96_000, 256), (192_000, 1024),
    ])
    func neverClicks(rate: Double, frames: Int) {
        var random = SeededRandom(UInt64(rate))
        let isOne = frames != 256
        let bench = Bench(rate: rate, frames: frames, isInterleaved: isOne) { source, channel, frame in
            Self.height(source, channel) - 0.25 + 0.2 * sin(2 * .pi * Float(frame % 480) / 480)
        }
        bench.volume(0)
        bench.run(0.5)
        bench.forget()
        for _ in 0..<600 {
            switch Int.random(in: 0..<4, using: &random) {
            case 0: bench.wishes.release()
            default:
                let one = channel(.random(in: 0..<3, using: &random), .random(in: 0..<2, using: &random))
                bench.press(Bool.random(using: &random) ? .sent : .received, one)
            }
            bench.run([0.001, 0.005, 0.015, 0.03, 0.2].randomElement(using: &random)!)
        }
        // The steepest a sine of 100 Hz and the fade can be together.
        let allowed = Float(0.2 * 2 * .pi * 100 / rate + 0.5 * 1.5 / (0.02 * rate)) * 1.05
        #expect(largestStep([0] + bench.left) <= allowed, "\(largestStep(bench.left)) of \(allowed)")
        #expect(bench.left.contains { abs($0) > 0.2 })
    }

    @Test("Never louder than the limit, and rubbish is silence") func limit() {
        for (name, value) in [("full", 1), ("far too loud", 1000), ("minus", -30)] as [(String, Float)] {
            let bench = Bench { _, _, frame in value * sin(2 * .pi * Float(frame % 480) / 480) }
            bench.volume(0)
            bench.press(.received, channel(2, 1))
            bench.run(1.5)
            #expect((bench.left.map(abs).max() ?? 9) <= 0.5012, "\(name)")
            #expect(bench.left.suffix(4800).contains { abs($0) > 0.45 }, "\(name)")
        }
        for rubbish in [Float.nan, .infinity, -.infinity] {
            let bench = Bench { _, _, frame in frame % 3 == 0 ? rubbish : 0.1 }
            bench.press(.sent, channel(0, 0))
            bench.run(1)
            #expect(bench.left.allSatisfy { $0.isFinite && abs($0) <= 0.5012 })
        }
        var limiter = CueLimiter(rate: 48_000)
        #expect(limiter.limit(.nan) == 0 && limiter.limit(0.3) == 0.3)
        #expect(abs(limiter.limit(4) - 0.501) < 1e-6 && limiter.limit(0.1) < 0.02)
        for _ in 0..<48_000 { _ = limiter.limit(0) }
        #expect(abs(limiter.limit(0.1) - 0.1) < 1e-4)
    }

    /// Whoever moves the slider too far has time to let go. Quieter goes at once.
    @Test("Gets louder only slowly, and quieter at once") func volume() {
        let bench = Bench { _, _, _ in 0.4 }
        #expect(bench.wishes.volume.load(ordering: .relaxed) == 0.1)
        bench.press(.sent, channel(0, 0))
        bench.run(1)
        bench.forget()
        bench.volume(0)
        bench.run(1)
        // 20 dB at 40 dB per second.
        let there = bench.left.firstIndex { $0 > 0.399 } ?? 0
        #expect((22_000...26_000).contains(there), "\(there)")
        for (one, later) in zip(bench.left, bench.left.dropFirst(2400)) { #expect(later <= one * 1.27) }
        bench.forget()
        bench.volume(-40)
        bench.run(0.1)
        #expect((bench.left.firstIndex { $0 < 0.0041 } ?? .max) < 3000)
        #expect(largestStep([0.4] + bench.left) < 0.4 * 5 / 960)
    }

    @Test("Nobody says that he is still there: silent") func signOfLife() {
        let bench = Bench { _, _, _ in 0.5 }
        bench.press(.sent, channel(0, 0))
        bench.run(1)
        #expect(bench.left.last == 0.05)
        bench.forget()
        bench.run(1, keepsAlive: false)
        let end = bench.left.lastIndex { $0 != 0 } ?? .max
        #expect((48 * 495...48 * 540).contains(end), "\(end)")
        // A sign that comes too late does not wake it up again. Only pressing does.
        bench.forget()
        bench.run(1)
        #expect(bench.left.allSatisfy { $0 == 0 } && bench.wishes.wish == CueWishes.nothing)
        bench.press(.sent, channel(0, 0))
        bench.run(0.5)
        #expect(bench.left.last == 0.05)
        // The computer sleeps for an hour. Not a single block of it is heard after that.
        bench.pass(3600)
        bench.forget()
        bench.run(1, keepsAlive: false)
        #expect((bench.left.lastIndex { $0 != 0 } ?? 0) < 48 * 30)
    }

    @Test("A card with one channel, and one that asks for too much") func oddCards() {
        let mono = Bench(channels: 1) { _, _, _ in 0.5 }
        mono.press(.sent, channel(0, 0))
        mono.run(1)
        #expect(mono.left.last == 0.05)
        let large = Bench(frames: 5000) { _, _, _ in 0.5 }
        large.press(.sent, channel(0, 0))
        large.run(1)
        #expect(large.left.allSatisfy { $0 == 0 })
        let feeds = (0..<CueWishes.feeds).map { _ in CueFeed() }
        #expect(CueVoice(rate: 1000, CueWishes(), feeds) == nil)
        #expect(CueVoice(rate: 48_000, CueWishes(), [CueFeed()]) == nil)
    }

    // MARK: Several devices

    /// Every device has a clock of its own, and its blocks come in between those of the others.
    @Test("Devices with clocks of their own: no gap, and quickly from one to the other")
    func severalDevices() {
        let bench = Bench(rate: 44_100, frames: 512) { _, channel, _ in channel.slot == 0 ? 0.5 : 0.25 }
        bench.volume(0)
        bench.timelines[1] = 3
        bench.paces[0] = (0.2, 10)
        bench.paces[1] = (0, 40)
        bench.paces[4] = (3.7, -60)
        bench.run(1)
        func isSteady(_ level: Float) -> Bool { bench.left.allSatisfy { abs($0 - level) < 1e-4 } }
        for (slot, level) in [(0, Float(0.5)), (1, 0.25), (0, 0.5)] {
            bench.forget()
            bench.press(.received, channel(slot, 1))
            bench.run(0.15)
            // From one to the other: out, a short pause and in again, without a step.
            let silent = Double(bench.left.count { abs($0) < 1e-6 }) / 44.1
            #expect(bench.left.last.map { abs($0 - level) < 1e-4 } == true && silent < 80, "\(silent)")
            #expect(largestStep(bench.left) <= 0.5 * 1.5 / 882 * 1.01)
            bench.forget()
            bench.run(20)
            #expect(isSteady(level), "\(slot)")
        }
        // The stream moves to another timeline while somebody listens.
        bench.forget()
        bench.timelines[0] = 6
        bench.run(0.2)
        #expect(bench.left.last.map { abs($0 - 0.5) < 1e-4 } == true)
        // Its old timeline has nothing more, so the ring fades it out within a millisecond. That is no click.
        #expect(largestStep(bench.left) <= 0.5 * 1.5 / 40)
        bench.forget()
        bench.run(5)
        #expect(isSteady(0.5))
        bench.press(.sent, channel(1, 0))
        bench.run(0.15)
        bench.forget()
        bench.run(5)
        #expect(isSteady(0.25))
    }

    /// As in the app: eight sources with a tap each, and packets of eight streams through a `Receiver` and
    /// its tap. Every channel has a level of its own.
    @Test("The taps take the right one of all 128 channels") func theRightOne() {
        struct Levels: BlockSource {
            let slot: Int
            func fill(_ block: borrowing OutgoingBlock) -> Bool {
                for channel in 0..<block.channels {
                    block.samples(of: channel)?.update(repeating: Float(slot * 8 + channel + 1) / 256)
                }
                return true
            }
        }
        let wishes = CueWishes { 1 }
        let player = tapsOnly(wishes)
        let sources = (0..<8).map { player.tap(Levels(slot: $0), slot: $0) }
        var talkers: [Int: TestTalker] = [:]
        for slot in 0..<8 {
            talkers[slot] = TestTalker(ssrc: UInt32(slot + 1)) { channel, _ in
                Int32(slot * 8 + channel + 65) << 15
            }
        }
        let network = ReceiverBench(talkers)
        let tapped = player.tap(Nothing())
        network.onBlock = { [unowned network] block in tapped.take(SoundBlock(block, of: network.receiver)) }
        wishes.isListening.store(true, ordering: .relaxed)
        wishes.volume.store(0.5, ordering: .relaxed)
        let voice = CueVoice(rate: 48_000, wishes, player.feeds)!
        let buffers = CardBuffers(channels: 2, frames: 48 * 5)
        var samples = [Float](repeating: 0, count: 8 * 48)
        func run(_ seconds: Double) {
            for _ in 0..<Int(seconds * 200) {
                for _ in 0..<5 {
                    network.run(0.001)
                    for source in sources {
                        _ = source.fill(&samples, channels: 8, at: network.now - FrameTime.millisecond)
                    }
                }
                buffers.silence()
                voice.play(buffers.list, at: network.now + 5 * FrameTime.millisecond, now: network.now)
            }
        }
        run(3)
        for source in [CuePlayer.Source.sent, .received] {
            for index in 0..<NetworkChannel.count {
                wishes.press(CueWishes.number(source, NetworkChannel(index)!))
                run(0.1)
                let level = Float(index + (source == .sent ? 1 : 65)) / 256 * 0.5
                #expect(abs(buffers.sample(100, 0) - level) < 1e-4, "\(source) \(index)")
            }
        }
    }

    /// The same with packets, a `Receiver` and the tap, as in the app.
    @Test("Packets of two devices, 3.7 ms apart and at different speeds") func twoDevices() {
        let wishes = CueWishes { 1 }
        let player = tapsOnly(wishes)
        let talkers = [
            0: TestTalker(channels: 2, ppm: 40, sound: { _, _ in 4_194_304 }),
            1: TestTalker(channels: 2, ssrc: 2, ppm: -60, sound: { _, _ in 2_097_152 })
                .with { $0.delay = { _, _ in 3.9 } },
        ]
        let network = ReceiverBench(talkers)
        network.receiver.expect(nil, in: 1, on: 3)
        network.receiver.expect(talkers[1]!.stream, in: 1, on: 3)
        let tapped = player.tap(Nothing())
        network.onBlock = { [unowned network] block in tapped.take(SoundBlock(block, of: network.receiver)) }
        wishes.isListening.store(true, ordering: .relaxed)
        wishes.volume.store(1, ordering: .relaxed)
        let voice = CueVoice(rate: 48_000, wishes, player.feeds)!
        let buffers = CardBuffers(channels: 2, frames: 48 * 5)
        var heard: [Float] = []
        func run(_ seconds: Double) {
            for _ in 0..<Int(seconds * 200) {
                network.run(0.005)
                buffers.silence()
                voice.play(buffers.list, at: network.now + 5 * FrameTime.millisecond, now: network.now)
                heard += (0..<buffers.frames).map { buffers.sample($0, 0) }
            }
        }
        run(4)
        for (slot, level) in [(0, Float(0.5)), (1, 0.25), (0, 0.5), (1, 0.25)] {
            wishes.press(CueWishes.number(.received, channel(slot, 1)))
            run(0.3)
            heard = []
            run(20)
            #expect(heard.allSatisfy { abs($0 - level) < 1e-4 }, "\(slot)")
        }
        // The first device moves to a timeline of its own as well.
        wishes.press(CueWishes.number(.received, channel(0, 0)))
        run(0.3)
        heard = []
        network.receiver.expect(talkers[0]!.stream, in: 0, on: 5)
        run(4)
        #expect(largestStep(heard) <= 0.5 * 1.5 / 40)
        heard = []
        run(5)
        #expect(heard.allSatisfy { abs($0 - 0.5) < 1e-4 })
    }

    // MARK: What the network notices of it

    /// Eight streams with eight channels each, as a sender would ask for them.
    @Test("Exactly the same goes out, with and without somebody listening") func nothingChanges() {
        struct Numbers: BlockSource {
            let slot: Int
            func fill(_ block: borrowing OutgoingBlock) -> Bool {
                for channel in 0..<block.channels {
                    guard let room = block.samples(of: channel) else { continue }
                    for i in room.indices { room[i] = Float(slot * 1000 + channel * 100 + i) }
                }
                return slot != 5
            }
        }
        let wishes = CueWishes()
        let player = tapsOnly(wishes)
        let sources = (0..<8).map { (Numbers(slot: $0), player.tap(Numbers(slot: $0), slot: $0)) }
        let room = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 8 * 48)
        defer { room.deallocate() }
        for listens in [false, true] {
            wishes.isListening.store(listens, ordering: .relaxed)
            for tapped in [0, 1, 9, 64, 70, 128] {
                wishes.tapped.store(tapped, ordering: .relaxed)
                for time in 1...3 as ClosedRange<Int64> {
                    for (plain, tapped) in sources {
                        room.initialize(repeating: 0, count: 2 * 8 * 48)
                        let one = plain.fill(OutgoingBlock(time: time, channels: 8, samples: room))
                        let two = tapped.fill(OutgoingBlock(time: time, channels: 8, samples: room + 8 * 48))
                        #expect(one == two && memcmp(room, room + 8 * 48, 8 * 48 * 4) == 0)
                    }
                }
            }
        }
    }

    /// Real packets, a `Receiver` and the tap. Behind it is a sink that writes everything down.
    @Test("Exactly the same comes in, and the right channel is heard") func received() {
        final class Everything: BlockSink {
            let sound = Mutex<[[Float]]>([])
            func take(_ block: borrowing SoundBlock) {
                for slot in 0..<8 {
                    for channel in 0..<block.audibleChannels(in: slot) {
                        guard let samples = block.sound(in: slot, channel: channel) else { continue }
                        let one = Array(UnsafeBufferPointer(start: samples, count: SoundBlock.frames))
                        sound.withLock { $0.append(one) }
                    }
                }
            }
        }
        let wishes = CueWishes { 1 }
        let player = tapsOnly(wishes)
        let (plain, behind) = (Everything(), Everything())
        let tapped = player.tap(behind)
        let network = ReceiverBench([
            0: TestTalker(channels: 8, sound: numbers()),
            2: TestTalker(channels: 2, ssrc: 2, sound: numbers(1)),
        ])
        var allocations = 0
        network.onBlock = { [unowned network] block in
            plain.take(SoundBlock(block, of: network.receiver))
            tapped.take(SoundBlock(block, of: network.receiver))
            let quiet = player.tap(Nothing())
            allocations += AllocationCounter.count { quiet.take(SoundBlock(block, of: network.receiver)) }
        }
        for (listens, number) in [(false, 0), (true, 0), (true, 1), (true, 65), (true, 82), (true, 128)] {
            wishes.isListening.store(listens, ordering: .relaxed)
            wishes.tapped.store(number, ordering: .relaxed)
            network.run(0.3)
        }
        #expect(allocations == 0)
        let (one, two) = (plain.sound.withLock { $0.map(\.self) }, behind.sound.withLock { $0.map(\.self) })
        #expect(one.count > 1000 && one == two)
    }

    private struct Nothing: BlockSink {
        func take(_: borrowing SoundBlock) {}
    }

    @Test("Architecture: copying a channel takes no lock, no memory and no time") func costsNothing() {
        let (feed, wishes) = (CueFeed(), CueWishes())
        let sound = [Float](repeating: 0.5, count: 48)
        sound.withUnsafeBufferPointer { sound in
            // Nobody reads. The memory is full after an eighth of a second, and nothing else happens.
            #expect(AllocationCounter.count {
                for i in 0..<10_000 as Range<Int64> { feed.note(at: i, i % 2 == 0 ? sound.baseAddress : nil) }
            } == 0)
        }
        var (count, times) = (0, [Int64]())
        feed.readAll { time, samples in
            count += samples?[0] == (time % 2 == 0 ? 0.5 : nil) ? 1 : 0
            times.append(time)
        }
        #expect(count == 128 && times == Array(0..<128))
        // The same time twice: the first one counts.
        feed.note(at: 7, nil)
        feed.note(at: 7, nil)
        count = 0
        feed.readAll { _, _ in count += 1 }
        #expect(count == 1)

        let others = (1..<CueWishes.feeds).map { _ in CueFeed() }
        let voice = CueVoice(rate: 44_100, wishes, [feed] + others)!
        let buffers = CardBuffers(channels: 2, frames: 512)
        wishes.press(1)
        var time: Int64 = 1_000_000_000
        #expect(AllocationCounter.count {
            for i in 0..<2000 {
                time += 11_609_977
                if i % 100 == 0 { wishes.press(i % 129) }
                for k in 0..<11 as Range<Int64> { feed.note(at: time + k * 1_000_000, nil) }
                wishes.answer(wishes.tapped.load(ordering: .relaxed), into: 0)
                voice.play(buffers.list, at: time, now: time)
            }
        } == 0)
    }
}

extension Bench {
    /// In decibels, as the player would set it.
    func volume(_ decibels: Double) { wishes.volume.store(Float(pow(10, decibels / 20)), ordering: .relaxed) }
}

/// Waits until it is true. `false`: it took too long.
private func until(_ seconds: Double = 5, _ isTrue: () -> Bool) async -> Bool {
    let end = HostClock.now + Int64(seconds * 1e9)
    while !isTrue() {
        if HostClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

/// The same with a card that runs on its own, and a thread that sends. In real time.
@Suite(.serialized) struct CuePlayerTests {
    private struct Tone: BlockSource {
        func fill(_ block: borrowing OutgoingBlock) -> Bool {
            for channel in 0..<block.channels { block.samples(of: channel)?.update(repeating: 0.5) }
            return true
        }
    }

    /// Asks eight sources every millisecond, like a sender, and measures how long that takes.
    private final class Sending: Sendable {
        private let isOver = Atomic(false)
        private let isDone = Atomic(false)
        /// In nanoseconds, for all eight.
        let longest = Atomic<Int64>(0)
        let blocks = Atomic(0)

        init(_ player: CuePlayer) {
            let sources = (0..<8).map { player.tap(Tone(), slot: $0) }
            let thread = Thread { [self] in
                let room = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 48)
                room.initialize(repeating: 0, count: 8 * 48)
                var time = HostClock.now
                while !isOver.load(ordering: .relaxed) {
                    time += FrameTime.millisecond
                    mach_wait_until(HostClock.ticks(at: time))
                    let begin = HostClock.now
                    for source in sources {
                        _ = source.fill(OutgoingBlock(
                            time: time - FrameTime.millisecond, channels: 8, samples: room))
                    }
                    longest.max(HostClock.now - begin, ordering: .relaxed)
                    blocks.add(1, ordering: .relaxed)
                }
                room.deallocate()
                isDone.store(true, ordering: .releasing)
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }

        func stop() async {
            isOver.store(true, ordering: .relaxed)
            while !isDone.load(ordering: .acquiring) { await pause(0.002) }
        }
    }

    private let cards = PretendedDevices(["one": .init(name: "Headphones"), "two": .init(rate: 48_000)])

    /// As a window would do it, for so long.
    private func hold(
        _ player: CuePlayer, _ seconds: Double, _ isEnough: () -> Bool = { false }
    ) async -> Bool {
        let end = HostClock.now + Int64(seconds * 1e9)
        while HostClock.now < end {
            player.keepAlive()
            if isEnough() { return true }
            await pause(0.05)
        }
        return isEnough()
    }

    /// The same level in both outputs for half a second, and never more than that. These threads are no
    /// real-time threads, so if this computer has too much to do, something may be missing. Then it looks
    /// again.
    private func isSteady(_ player: CuePlayer, _ level: Float) async -> Bool {
        for _ in 0..<5 {
            cards.forget()
            _ = await hold(player, 0.5)
            let sound = cards.sound
            guard sound.count > 15_000, sound.allSatisfy({ $0.left == $0.right && $0.left < level + 1e-4 })
            else { return false }
            if sound.allSatisfy({ $0.left > level - 1e-4 }) { return true }
        }
        return false
    }

    @Test("Opens the card only when somebody presses, and lets it go after five seconds")
    func opensLate() async {
        let player = CuePlayer(uid: "one", cards)
        let sending = Sending(player)
        #expect(await until { player.status == .ready })
        await pause(0.5)
        #expect(cards.openCount == 0)
        player.press(.sent, channel(3, 2))
        #expect(player.status == .opening || player.status == .hearing(.sent, channel(3, 2)))
        #expect(await hold(player, 3) { player.status == .hearing(.sent, channel(3, 2)) })
        _ = await hold(player, 0.5)
        #expect(await isSteady(player, 0.05))
        let released = HostClock.now
        player.release()
        #expect(await until(0.2) { player.status == .ready })
        await pause(0.2)
        #expect(cards.sound.suffix(4000).allSatisfy { $0.left == 0 } && cards.inUse == 1)
        #expect(await until(7) { cards.inUse == 0 })
        let kept = Double(HostClock.now - released) / 1e9
        #expect((4.8...5.7).contains(kept), "\(kept)")
        // While it was still open, the next one would have been heard almost at once. Now it takes a little
        // longer.
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 3) { player.status == .hearing(.sent, channel(0, 0)) })
        #expect(cards.openCount == 2)
        await sending.stop()
    }

    @Test("Letting go got lost: silent after half a second") func lostRelease() async {
        let player = CuePlayer(uid: "two", cards)
        let sending = Sending(player)
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 3) { player.status == .hearing(.sent, channel(0, 0)) })
        _ = await hold(player, 0.6)
        let last = HostClock.now
        #expect(await until(1) { player.status == .ready })
        let took = Double(HostClock.now - last) / 1e9
        #expect((0.4...0.65).contains(took), "\(took)")
        await pause(0.2)
        #expect(cards.sound.suffix(2000).allSatisfy { $0.left == 0 })
        await sending.stop()
    }

    @Test("No card, a missing one, a refusal, and never another one instead") func cardsComeAndGo() async {
        let player = CuePlayer(uid: nil, cards)
        let sending = Sending(player)
        #expect(player.status == .off && player.volume == -20 && player.chosen == nil)
        player.press(.sent, channel(0, 0))
        await pause(0.3)
        #expect(player.status == .off && cards.openCount == 0)
        cards.change("one") { $0.isThere = false }
        player.choose("one")
        #expect(await until { player.status == .missing })
        player.press(.sent, channel(0, 0))
        _ = await hold(player, 0.5)
        #expect(player.status == .missing && cards.openCount == 0)
        player.release()
        // It is back. Nobody has to press for the window to know.
        cards.change("one") { $0.isThere = true }
        #expect(await until(5) { player.status == .ready })
        cards.change("one") { $0.error = -66 }
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 1) { player.status == .problem(-66) })
        // Another program has it for itself alone.
        cards.change("one") { $0.error = kAudioDevicePermissionsError }
        #expect(await hold(player, 4) { player.status == .inUse })
        cards.change("one") { $0.error = 0 }
        #expect(await hold(player, 4) { player.status == .hearing(.sent, channel(0, 0)) })
        // Unplugged while somebody listens.
        cards.change("one") { $0.isThere = false }
        #expect(await hold(player, 4) { player.status == .missing })
        #expect(cards.inUse == 0)
        player.volume = -6
        player.choose("one")
        #expect(player.volume == -6)
        player.choose("two")
        #expect(player.volume == -20)
        // Another card is silent until somebody presses again.
        _ = await hold(player, 0.5)
        #expect(player.status == .ready && cards.inUse == 0)
        player.volume = 99
        #expect(player.volume == 0)
        player.volume = .nan
        #expect(player.volume == 0)
        player.volume = -500
        #expect(player.volume == -60)
        await sending.stop()
    }

    /// The old one refuses, but only after another one was chosen. That says nothing about the new one.
    @Test("Another card while the old one still opens: never its trouble") func neverTheOldTrouble() async {
        cards.change("one") { ($0.hangsFor, $0.error) = (0.4, -66) }
        cards.change("two") { $0.hangsFor = 0.4 }
        let player = CuePlayer(uid: "one", cards)
        let sending = Sending(player)
        player.press(.sent, channel(0, 0))
        await pause(0.15)
        player.choose("two")
        player.press(.sent, channel(0, 0))
        var isWrong = false
        #expect(await hold(player, 3) {
            if case .problem = player.status { isWrong = true }
            return player.status == .hearing(.sent, channel(0, 0))
        })
        #expect(!isWrong && player.chosen == "two")
        await sending.stop()
    }

    /// The card runs, but nothing is being sent at all. Then nobody claims that anything is heard.
    @Test func nothingIsSent() async {
        let player = CuePlayer(uid: "two", cards)
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 1.5) { player.status == .hearing(.sent, channel(0, 0)) } == false)
        #expect(player.status == .opening && cards.inUse == 1)
        #expect(cards.sound.allSatisfy { $0.left == 0 })
    }

    @Test("A card that asks for nothing is tried again") func stuckCard() async {
        cards.change("two") { $0.isStuck = true }
        let player = CuePlayer(uid: "two", cards)
        let sending = Sending(player)
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 4) { cards.openCount >= 2 })
        #expect(player.status == .opening)
        cards.change("two") { $0.isStuck = false }
        #expect(await hold(player, 4) { player.status == .hearing(.sent, channel(0, 0)) })
        #expect(cards.inUse == 1)
        await sending.stop()
    }

    /// Another card, or nobody needs the player any more, while something is heard.
    @Test("Fades out before the card is closed", arguments: [true, false])
    func endsGently(chooses: Bool) async {
        var player: CuePlayer? = CuePlayer(uid: "one", cards)
        player!.volume = 0
        let sending = Sending(player!)
        player!.press(.sent, channel(0, 0))
        #expect(await hold(player!, 3) { player!.status == .hearing(.sent, channel(0, 0)) })
        _ = await hold(player!, 0.6)
        cards.forget()
        _ = await hold(player!, 0.1)
        if chooses { player!.choose("two") } else { player = nil }
        #expect(await until(1) { cards.inUse == 0 })
        await pause(0.1)
        let sound = cards.sound.map(\.left)
        #expect(sound.contains { $0 > 0.4 } && sound.suffix(512).allSatisfy { $0 == 0 })
        // If the computer has too much to do, the bridge fades within a millisecond. Even that is no click.
        #expect(largestStep(sound) < 0.02, "\(largestStep(sound))")
        await sending.stop()
    }

    @Test("Another rate: it goes on by itself") func anotherRate() async {
        let player = CuePlayer(uid: "one", cards)
        let sending = Sending(player)
        player.press(.sent, channel(0, 0))
        #expect(await hold(player, 3) { player.status == .hearing(.sent, channel(0, 0)) })
        cards.change("one") { $0.rate = 96_000 }
        #expect(await hold(player, 2) { cards.openCount == 2 })
        #expect(await hold(player, 3) { player.status == .hearing(.sent, channel(0, 0)) })
        _ = await hold(player, 0.6)
        #expect(await isSteady(player, 0.05))
        await sending.stop()
    }

    /// The driver of the card takes three seconds for everything. Neither the window nor the network may
    /// notice.
    @Test("A card that hangs disturbs nobody") func hangingCard() async {
        let without = CuePlayer(uid: nil, cards)
        let quiet = Sending(without)
        await pause(2)
        let usual = quiet.longest.load(ordering: .relaxed)
        await quiet.stop()

        cards.change("one") { $0.hangsFor = 3 }
        var player: CuePlayer? = CuePlayer(uid: "one", cards)
        let sending = Sending(player!)
        await pause(0.2)
        var longest = 0.0
        func measure(_ what: () -> Void) {
            let begin = HostClock.now
            what()
            longest = max(longest, Double(HostClock.now - begin) / 1e6)
        }
        for i in 0..<40 {
            measure { player!.press(.sent, channel(i % 8, 0)) }
            await pause(0.02)
            measure { player!.keepAlive() }
            measure { _ = player!.status }
            measure { player!.volume = Double(-i) }
            if i % 3 == 0 { measure { player!.release() } }
        }
        measure { player!.choose("two") }
        measure { player!.choose("one") }
        measure { player!.press(.sent, channel(0, 0)) }
        measure { player = nil }
        await pause(3.5)
        let most = sending.longest.load(ordering: .relaxed)
        print("""
            Eight streams while a card hangs: at most \((Double(most) / 1000).text()) µs per millisecond, \
            without anybody listening \((Double(usual) / 1000).text()) µs; the window waited \
            \(longest.text(2)) ms at most
            """)
        // The card takes three seconds. Anything near that would mean that somebody has waited for it.
        #expect(longest < 50 && most < 20_000_000 && sending.blocks.load(ordering: .relaxed) > 4000)
        await sending.stop()
        #expect(await until(8) { cards.inUse == 0 })
    }
}
