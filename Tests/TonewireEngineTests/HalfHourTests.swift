// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireEngine
@testable import TonewireNet

/// Half an hour of sound from the card to the blocks that a sender would put into its packets, in artificial
/// time. The card, the engine and the sender do what they do in reality, only without threads.
private final class HalfHour {
    static let channels = 16
    private static let frames = 256
    /// The clock of the card is faster than the one of the computer by this many millionths.
    private static let ppm = 70.0

    let card = PretendedCard()
    let network: PretendedNetwork
    let worker: Worker
    private let time = Counter(1_000_000 * FrameTime.second)
    private let beginning: Int64
    private var random = SeededRandom(3)
    /// Every channel always has the same value, and each of them another one.
    private let samples: [Float]
    private var recorded = 0
    private var due: Int64
    private var stepDue: Int64
    private(set) var light = Light.yellow
    private let room = UnsafeMutablePointer<Float>.allocate(capacity: 8 * OutgoingBlock.frames)

    /// Of the last block of every channel: how loud it is, and whether everything was as it should be.
    private(set) var isPerfect = false
    private(set) var isSilent = false
    /// A sample was in the wrong place, or a step was too steep.
    private(set) var mistakes = 0
    private var last = [Float](repeating: 0, count: channels)

    static func value(_ channel: Int) -> Float { Float(channel + 1) / 20 }

    init() {
        let time = time
        let network = PretendedNetwork { time.value }
        network.change { ($0.clock, $0.listensFor) = (PretendedNetwork.clock, FrameTime.second) }
        self.network = network
        beginning = time.value
        (due, stepDue) = (time.value, time.value)
        samples = (0..<Self.frames * Self.channels).map { Self.value($0 % Self.channels) }
        worker = Worker(Worker.Parts(
            card: card, openOutlet: network.open, openInlet: network.listen, openSearch: network.search,
            flows: { toNetwork, now in toNetwork.bridge.status(at: now).isPlaying }))
        card.change { $0.driver = CardState.Driver(name: "Stage", channels: Self.channels) }
    }

    deinit { room.deallocate() }

    var dropouts: Int { worker.sending?.toNetwork.bridge.status(at: time.value).dropouts ?? 0 }

    func run(_ seconds: Double, _ each: () -> Void = {}) {
        for _ in 0..<Int(seconds * 1000) {
            time.value += FrameTime.millisecond
            let now = time.value
            record(until: now)
            if now >= stepDue {
                stepDue = now + FrameTime.second / 4
                light = worker.step(at: now, Worker.Wish(setup: .test(channels: Self.channels))).light
            }
            send(at: now)
            each()
        }
    }

    /// The thread of the card is up to 2 ms late.
    private func record(until now: Int64) {
        while due <= now {
            let length = Double(Self.frames) * 1e9 / (48_000 * (1 + Self.ppm / 1e6))
            let begin = beginning + Int64(Double(recorded) * length)
            recorded += 1
            samples.withUnsafeBufferPointer { samples in
                card.give { toNetwork in
                    toNetwork.take(frames: Self.frames, at: begin, now: now) {
                        (samples.baseAddress! + $0, Self.channels)
                    }
                }
            }
            due =
                beginning + Int64(Double(recorded + 1) * length) + .random(in: 0...2_000_000, using: &random)
        }
    }

    private func send(at now: Int64) {
        guard let toNetwork = worker.sending?.toNetwork else { return }
        (isPerfect, isSilent) = (true, true)
        let steepest = 1.6 * Float(Self.channels) / 20 / 240
        for slot in 0..<Self.channels / 8 {
            room.update(repeating: 0, count: 8 * OutgoingBlock.frames)
            let block = OutgoingBlock(time: now - FrameTime.millisecond, channels: 8, samples: room)
            _ = toNetwork.fill(block, slot, now: now)
            for i in 0..<8 {
                let channel = slot * 8 + i
                let value = Self.value(channel)
                for frame in 0..<OutgoingBlock.frames {
                    let sample = room[i * OutgoingBlock.frames + frame]
                    if abs(sample - last[channel]) > steepest || sample > value * 1.001 || sample < 0 {
                        mistakes += 1
                    }
                    if abs(sample - value) > value * 0.001 { isPerfect = false }
                    if sample != 0 { isSilent = false }
                    last[channel] = sample
                }
            }
        }
    }
}

@Suite struct HalfHourTests {
    @Test(
        "Half an hour, with a card that goes and comes back. Every channel in its place, and no click"
    )
    func halfHour() {
        let it = HalfHour()
        var (perfect, blocks) = (0, 0)
        it.run(4)
        // The thread sanitizer needs a hundred times as long, and there is only one thread.
        for round in 0..<(hasThreadSanitizer ? 3 : 6) {
            // Five minutes in which nothing happens.
            let before = it.dropouts
            var isEveryBlockPerfect = true
            it.run(hasThreadSanitizer ? 1 : 295) {
                blocks += 1
                if it.isPerfect { perfect += 1 } else { isEveryBlockPerfect = false }
            }
            // Without `it` in there: a failed test would print all of its sound.
            let (after, light) = (it.dropouts, it.light)
            #expect(isEveryBlockPerfect && after == before && light == .green, "round \(round)")
            switch round % 3 {
            case 0: it.card.change { $0.restart() }
            case 1: it.card.change { $0.isMute = true }
            default: it.card.restart()
            }
            it.run(1)
            let isSilent = it.isSilent
            #expect(isSilent, "round \(round)")
            it.card.change { ($0.isLoaded, $0.isMute) = (true, false) }
            it.run(4)
            let isPerfect = it.isPerfect
            #expect(isPerfect, "round \(round)")
        }
        let status = it.worker.sending?.toNetwork.bridge.status(at: HostClock.now)
        print("Engine: half an hour, \(perfect) of \(blocks) blocks perfect, \(status?.dropouts ?? -1) fades")
        let (mistakes, wrongOpenings) = (it.mistakes, it.card.now.mistakes)
        let outlets = it.network.now.outlets
        #expect(mistakes == 0 && wrongOpenings == 0 && outlets == 1)
    }
}
