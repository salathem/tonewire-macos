// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireAudio
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Sound cards that do not exist: only a real-time thread with a clock of its own. One records, the other one plays
/// what has gone over the network. No real card is ever opened here.
private final class PretendedCards: Sendable {
    static let hertz = 1000.0
    /// The second channel changes between these two that often, to measure the time.
    static let stepLength = FrameTime.second / 2
    static let playedChannels = 3

    let toNetwork = CardToNetwork(rate: 48_000, channels: 2)!
    let fromNetwork = NetworkToCard(rate: 96_000, channels: playedChannels)!
    private let isOver = Atomic(false)
    private let running = Atomic(2)
    private let beginning = HostClock.now

    private static let capacity = 96_000 * 24
    /// What was played, one channel after the other.
    private nonisolated(unsafe) let played = UnsafeMutablePointer<Float>.allocate(
        capacity: capacity * playedChannels)
    /// When each of its frames was heard.
    private nonisolated(unsafe) let times = UnsafeMutablePointer<Int64>.allocate(capacity: capacity)
    private let filled = Atomic(0)
    private let isRecording = Atomic(false)

    init() {
        run("Card that records") { [self] in record() }
        run("Card that plays") { [self] in play() }
    }

    deinit {
        played.deallocate()
        times.deallocate()
    }

    func stop() async {
        isOver.store(true, ordering: .relaxed)
        while running.load(ordering: .acquiring) > 0 { await pause(0.005) }
    }

    func startRecording() {
        filled.store(0, ordering: .relaxed)
        isRecording.store(true, ordering: .releasing)
    }

    /// Everything since then, by channel, and when each frame was heard.
    func stopRecording() async -> (sound: [[Float]], times: [Int64]) {
        isRecording.store(false, ordering: .relaxed)
        await pause(0.05)
        let count = filled.load(ordering: .acquiring)
        let sound = (0..<Self.playedChannels).map {
            Array(UnsafeBufferPointer(start: played + $0 * Self.capacity, count: count))
        }
        return (sound, Array(UnsafeBufferPointer(start: times, count: count)))
    }

    /// 48 kHz, 50 millionths too fast, 512 frames at once.
    private func record() {
        let frames = 512
        let length = 1e9 / (48_000 * (1 + 50e-6))
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 2 * frames)
        defer { samples.deallocate(); running.subtract(1, ordering: .releasing) }
        var frame = 0
        while !isOver.load(ordering: .relaxed) {
            let time = beginning + Int64(Double(frame) * length)
            for i in 0..<frames {
                let moment = Double(frame + i) * length
                samples[2 * i] = Float(0.5 * sin(2 * .pi * Self.hertz * moment / 1e9))
                samples[2 * i + 1] = Int64(moment) / Self.stepLength % 2 == 0 ? -0.5 : 0.5
            }
            frame += frames
            mach_wait_until(HostClock.ticks(at: beginning + Int64(Double(frame) * length)))
            toNetwork.take(frames: frames, at: time) { (UnsafePointer(samples + $0), 2) }
        }
    }

    /// 96 kHz, 50 millionths too slow, 64 frames at once. It plays them one block after it has asked for them.
    private func play() {
        let frames = 64
        let length = 1e9 / (96_000 * (1 - 50e-6))
        let room = UnsafeMutablePointer<Float>.allocate(capacity: Self.playedChannels * frames)
        defer { room.deallocate(); running.subtract(1, ordering: .releasing) }
        var frame = 0
        while !isOver.load(ordering: .relaxed) {
            mach_wait_until(HostClock.ticks(at: beginning + Int64(Double(frame) * length)))
            let time = beginning + Int64(Double(frame + frames) * length)
            fromNetwork.render(frames: frames, at: time) { (room + $0, Self.playedChannels) }
            frame += frames
            let count = filled.load(ordering: .relaxed)
            guard isRecording.load(ordering: .acquiring), count + frames <= Self.capacity else { continue }
            for i in 0..<frames {
                times[count + i] = time + Int64(Double(i) * length)
                for channel in 0..<Self.playedChannels {
                    played[channel * Self.capacity + count + i] = room[i * Self.playedChannels + channel]
                }
            }
            filled.store(count + frames, ordering: .releasing)
        }
    }

    /// How long the sound took from one card to the other, in milliseconds, for every step in the second channel.
    func ways(_ sound: [Float], _ times: [Int64]) -> [Double] {
        zip(sound, sound.dropFirst()).enumerated().filter { $1.0 < 0 && $1.1 >= 0 || $1.0 >= 0 && $1.1 < 0 }.map {
            Double((times[$0.offset + 1] - beginning) % Self.stepLength) / 1e6
        }
    }
}

extension LoopbackTests {
    @Suite struct SoundCardWholeWayTests {
        @Test("Sections 6 and 7: twenty seconds from one sound card over the network to another one")
        func twentySeconds() async throws {
            let port = Loopback.freePort()
            let cards = PretendedCards()
            func channel(_ slot: Int, _ channel: Int) throws -> NetworkChannel {
                try #require(NetworkChannel(slot: slot, channel: channel))
            }
            // The first channel of the card goes into both streams.
            cards.toNetwork.connect(0, to: try channel(0, 0))
            cards.toNetwork.connect(1, to: try channel(0, 7))
            cards.toNetwork.connect(0, to: try channel(1, 1))
            cards.fromNetwork.connect(try channel(0, 0), to: 0)
            cards.fromNetwork.connect(try channel(0, 7), to: 1)
            cards.fromNetwork.connect(try channel(1, 1), to: 2)
            let speaker = Speaker()
            let groups = [Loopback.audioGroup(1), Loopback.audioGroup(2)]
            for (slot, channels) in [8, 2].enumerated() {
                speaker.sender.begin(
                    .test(groups[slot], port, id: UInt64(slot + 1), channels: channels),
                    from: try #require(cards.toNetwork.source(for: slot)))
            }
            let receiver = StreamReceiver(
                interface: Loopback.interface,
                streams: [WantedStream(0, groups[0], port), WantedStream(1, groups[1], port, channels: 2)],
                sink: cards.fromNetwork)
            let witness = Witness()
            receiver.start()
            defer { speaker.sender.stop(); receiver.stop(); witness.stop() }
            #expect(await until(10) { cards.fromNetwork.status.isPlaying && cards.toNetwork.status.isPlaying })
            #expect(await until { (0...1).allSatisfy { receiver.status[$0]?.stream.state == .playing } })
            await pause(1)

            let undisturbed = Float(0.5 * 2 * sin(.pi * PretendedCards.hertz / 96_000) * 1.005)
            var (attempts, late, dropouts, step) = (0, 0.0, 0, Float(0))
            var sound: [[Float]] = []
            var times: [Int64] = []
            repeat {
                attempts += 1
                let before = cards.fromNetwork.status.dropouts + cards.toNetwork.status.dropouts
                _ = witness.takeLatest()
                cards.startRecording()
                await pause(20)
                (sound, times) = await cards.stopRecording()
                late = witness.takeLatest()
                dropouts = cards.fromNetwork.status.dropouts + cards.toNetwork.status.dropouts - before
                step = largestStep(sound[0])
                // If this computer was too busy for real-time threads, that says nothing about us.
            } while (dropouts > 0 || step > undisturbed) && late > 1 && attempts < 3
            let ways = cards.ways(sound[1], times).sorted()
            let fits = stride(from: 0, to: sound[0].count - 9600, by: 96_000).map {
                SineFit(sound[0][$0..<$0 + 9600], near: PretendedCards.hertz, rate: 96_000 * (1 - 50e-6))
            }
            let (toNetwork, toCard) = (cards.toNetwork.status.delay ?? 0, cards.fromNetwork.status.delay ?? 0)
            let shown = Double(toNetwork + toCard) / 1e6
            let distance = fits.map(\.distance).min() ?? 0
            print("""
                From one card to the other: \(sound[0].count) frames, \(dropouts) dropouts, largest step \(step) of \
                \(undisturbed); everything else at least \(distance.text()) dB below the sine; \
                \((ways.first ?? 0).text(2)) to \((ways.last ?? 0).text(2)) ms from card to card; shown: \
                \((Double(toNetwork) / 1e6).text(2)) ms to the network, \((Double(toCard) / 1e6).text(2)) ms to the \
                card; this computer was up to \(late.text(2)) ms late; attempt \(attempts)
                """)
            #expect(dropouts == 0 && step <= undisturbed && sound[0].count > 96_000 * 19)
            #expect(fits.count >= 19 && fits.allSatisfy { $0.distance > 60 && abs($0.level - 0.5) < 0.002 })
            // Both streams together to the frame, also on this side.
            #expect(sound[0] == sound[2])
            // What it shows is true: together these two are the whole way, except for the network itself.
            #expect(ways.count >= 38 && ways.allSatisfy { $0 > shown - 0.5 && $0 < shown + 1.5 })
            // Whoever stops ends gently, and then it is silent.
            cards.startRecording()
            speaker.sender.stop()
            #expect(await until { !cards.fromNetwork.status.isPlaying })
            await pause(0.1)
            let (end, _) = await cards.stopRecording()
            #expect(largestStep(end[0]) < gentleStep(PretendedCards.hertz, level: 0.5, rate: 96_000))
            #expect(end[0].suffix(960).allSatisfy { $0 == 0 })
            await cards.stop()
        }
    }
}
