// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireEngine
@testable import TonewireNet

/// A card that does what our driver does when somebody leads it, a network with a clock of its own, and the
/// engine between them, in artificial time.
private final class LedCard {
    /// The driver changes its speed by so many millionths per second at most, and forgets a wish after ten
    /// seconds.
    private static let perSecond = 29.3
    private static let forgets = 10 * FrameTime.second

    let card = PretendedCard()
    let desk = PretendedDesk()
    let worker: Worker
    private let setup: Setup
    private let network: Double
    private let time = Counter(1_000_000 * FrameTime.second)
    private let beginning: Int64
    private var random = SeededRandom(9)
    private let samples = [Float](repeating: 0.5, count: 512)
    private let room = UnsafeMutablePointer<Float>.allocate(capacity: 2 * OutgoingBlock.frames)

    // The card.
    private(set) var speed = 0.0
    private var wish: (speed: Double, time: Int64) = (0, 0)
    private var seenWishes = 0
    private var frame: Int64 = 0
    private var blockBegin: Double
    // The network. Somebody still gives its clock.
    var hasClock = true
    private var packetDue: Double
    private var stepDue: Int64

    private(set) var gaps = 0
    private(set) var light = Light.yellow

    /// `network`: so many millionths faster than this computer.
    init(network: Double, delay: Int) {
        let time = time
        self.network = network
        (beginning, stepDue) = (time.value, time.value)
        (blockBegin, packetDue) = (Double(time.value), Double(time.value))
        let pretended = PretendedNetwork { time.value }
        pretended.change { ($0.clock, $0.listensFor) = (PretendedNetwork.clock, 0) }
        var setup = Setup.test()
        setup.sendDelay = delay
        self.setup = setup
        worker = Worker(Worker.Parts(
            card: card, openOutlet: pretended.open, openInlet: pretended.listen,
            openSearch: pretended.search,
            flows: { toNetwork, now in toNetwork.bridge.status(at: now).isPlaying }, desk: desk))
        card.change { $0.driver = CardState.Driver(name: setup.name, channels: 2, version: 2) }
    }

    deinit { room.deallocate() }

    var status: BufferStatus? { worker.sending?.toNetwork.bridge.status(at: time.value) }
    /// How far the card is beside the network since the beginning, in microseconds.
    var distance: Double {
        let theirs = (blockBegin - Double(beginning)) * (1 + network / 1e6)
        return (Double(frame) / 48_000 * 1e9 - theirs) / 1000
    }

    func run(_ seconds: Double) {
        let end = time.value + Int64(seconds * 1e9)
        while time.value < end {
            time.value += FrameTime.millisecond / 8
            let now = time.value
            play(until: now)
            if now >= stepDue {
                stepDue = now + FrameTime.second / 4
                let source = source(at: now)
                desk.change { $0.lead = source }
                light = worker.step(at: now, Worker.Wish(setup: setup)).light
            }
            while packetDue <= Double(now) {
                send(at: now)
                packetDue += 1e6 / (1 + network / 1e6)
            }
        }
    }

    private func source(at now: Int64) -> CardSteering.Source? {
        guard hasClock else { return nil }
        let duration = ClockEstimator.Clock.nominal / (1 + network / 1e6)
        let frames = (Double(now - beginning) / duration).rounded()
        return .network(PretendedNetwork.clock, ClockEstimator.Clock(
            timestamp: UInt32(truncatingIfNeeded: Int64(frames)), time: beginning + Int64(frames * duration),
            frameDuration: duration))
    }

    /// The thread of the card is up to 0.2 ms late.
    private func play(until now: Int64) {
        let frames = card.now.frames[.toNetwork] ?? 256
        while true {
            let length = Double(frames) / 48_000 * 1e9 / (1 + speed / 1e6)
            guard blockBegin + length + .random(in: 0...200_000, using: &random) <= Double(now) else {
                return
            }
            let begin = Int64(blockBegin)
            samples.withUnsafeBufferPointer { samples in
                card.give { toNetwork in
                    toNetwork.take(frames: frames, at: begin, now: now) { _ in (samples.baseAddress!, 1) }
                }
            }
            blockBegin += length
            frame += Int64(frames)
            let content = card.now
            if content.leads.count > seenWishes { wish = (content.leads.last!, now) }
            seenWishes = content.leads.count
            let aim = now - wish.time < Self.forgets ? wish.speed : 0
            let change = Self.perSecond * length / 1e9
            speed += min(max(aim - speed, -change), change)
            card.change { [frame, blockBegin] in
                $0.clock = CardSteering.Point(frame: frame, time: Int64(blockBegin))
            }
        }
    }

    private func send(at now: Int64) {
        guard let toNetwork = worker.sending?.toNetwork else { return }
        room.update(repeating: 0, count: 2 * OutgoingBlock.frames)
        let block = OutgoingBlock(time: now - FrameTime.millisecond, channels: 2, samples: room)
        _ = toNetwork.fill(block, 0, now: now)
        if (0..<2 * OutgoingBlock.frames).contains(where: { abs(room[$0] - 0.5) > 0.001 }) { gaps += 1 }
    }
}

@Suite struct LedCardTests {
    /// More than 300 millionths no `ClockBridge` makes up for, and nobody has to.
    @Test("A card that gets faster or slower loses nothing, also with the shortest delay", arguments: [
        (100.0, 3), (-100, 3), (300, 3), (17, 5), (-300, 10),
    ])
    func noGaps(_ case: (network: Double, delay: Int)) {
        let it = LedCard(network: `case`.network, delay: `case`.delay)
        it.run(2)
        let before = it.gaps
        // It becomes as fast as the network, and then stays beside it.
        it.run(300)
        let (place, delay) = (it.distance, it.status?.delay ?? 0)
        it.run(hasThreadSanitizer ? 60 : 600)
        let (gaps, light, drift) = (it.gaps - before, it.light, abs(it.distance - place))
        #expect(gaps == 0 && light == .green, "\(gaps) gaps")
        #expect(abs(it.speed - `case`.network) < 0.5 && drift < 20, "\(it.speed), \(drift) microseconds")
        // Nothing has to be converted any more, so what is on its way stays the same.
        let later = it.status?.delay ?? .max
        #expect(abs(later - delay) < 50_000, "\(delay), \(later)")
        // Nobody leads it any more. It goes back by itself.
        it.hasClock = false
        it.run(60)
        let after = it.gaps - before
        #expect(it.speed == 0 && after == 0, "\(it.speed), \(after) gaps")
    }
}
