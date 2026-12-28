// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireAudio
import TonewireCore
import TonewireTestSupport
@testable import TonewireEngine
@testable import TonewireNet

/// Devices, the network, a receiver with several timelines, the buffers of the engine and a card, in
/// artificial time. Every stream lies on the inputs from slot times 8 on.
private final class InputsBench {
    let network: ReceiverBench
    let inputs = StreamInputs(channels: 64)
    let frames: Int
    private let ppm: Double
    private var block = 0
    private let samples = UnsafeMutablePointer<Float>.allocate(capacity: 64 * 256)

    /// What was heard since `forget`, by input. Only of the first `recorded` channels of every stream.
    private(set) var heard: [Int: [Float]] = [:]
    /// By slot, of the first channel: how far two samples that follow each other were apart at most, and in
    /// how many blocks there was nothing at all.
    private(set) var largestStep = [Float](repeating: 0, count: 8)
    private(set) var silences = [Int](repeating: 0, count: 8)
    private var last = [Float](repeating: 0, count: 8)
    private var recorded = 0

    /// - Parameters:
    ///   - timelines: by slot.
    ///   - delay: of all streams, in milliseconds, except those in `own`.
    ///   - ppm: how much faster the clock of the card is.
    init(
        _ talkers: [Int: TestTalker], on timelines: [Int: Int], delay: Int, own: [Int: Int] = [:],
        ppm: Double = 0
    ) {
        network = ReceiverBench(talkers)
        frames = SoundDelay.cardFrames(sending: 100, receiving: [delay] + own.values)
        self.ppm = ppm
        inputs.setDelay(delay)
        inputs.use(timelines)
        var lanes = [StreamInputs.Lane?](repeating: nil, count: 8)
        for (slot, talker) in talkers {
            network.receiver.expect(nil, in: slot, on: timelines[slot]!)
            network.receiver.expect(talker.stream, in: slot, on: timelines[slot]!)
            lanes[slot] = StreamInputs.Lane(
                first: slot * 8, channels: talker.channels, delay: own[slot], timeline: timelines[slot]!)
        }
        _ = inputs.arrange(lanes, at: 0)
        for timeline in Set(timelines.values) {
            let delays = timelines.filter { $0.value == timeline }.map { own[$0.key] ?? delay }
            network.receiver.set(SoundDelay.timing(delays, cardFrames: frames), of: timeline)
        }
        network.onBlock = { [inputs, unowned network] block in
            inputs.take(SoundBlock(block, of: network.receiver))
        }
    }

    deinit { samples.deallocate() }

    /// Of the first `channels` channels of every stream everything is kept from now on.
    func forget(record channels: Int = 0) {
        (heard, recorded) = ([:], channels)
        largestStep = [Float](repeating: 0, count: 8)
        silences = [Int](repeating: 0, count: 8)
        _ = inputs.takeTroubles()
        network.forget()
    }

    func run(_ seconds: Double) {
        let length = Double(frames) / (48_000 * (1 + ppm / 1e6))
        let end = network.second + seconds
        while network.second < end - length / 2 {
            block += 1
            let time = Double(block) * length
            network.run(time - network.second)
            // A card asks one block ahead.
            let begin = network.beginning + Int64((time + length) * 1e9)
            inputs.render(frames: frames, at: begin) { [samples, frames] in (samples + $0 * frames, 1) }
            look()
        }
    }

    private func look() {
        for slot in network.talkers.keys where slot < 8 {
            for channel in 0..<recorded {
                let sound = UnsafeBufferPointer(start: samples + (slot * 8 + channel) * frames, count: frames)
                heard[slot * 8 + channel, default: []] += sound
            }
            var isSilent = true
            for i in 0..<frames {
                let value = samples[slot * 8 * frames + i]
                if value != 0 { isSilent = false }
                largestStep[slot] = max(largestStep[slot], abs(value - last[slot]))
                last[slot] = value
            }
            if isSilent { silences[slot] += 1 }
        }
    }

    /// Nothing was missing in these since `forget`, and the engine does not say so either. Only ask once.
    func areWhole(_ slots: Int...) -> Bool {
        let troubles = inputs.takeTroubles()
        return slots.allSatisfy { slot in
            let isWhole = largestStep[slot] <= undisturbedStep(440, level: 0.5) * 1.02 && silences[slot] == 0
                && troubles[slot].late == 0 && troubles[slot].leastReserve ?? 0 > 0
                && network.status(slot).late == 0
            if !isWhole {
                print(
                    "Slot \(slot): step \(largestStep[slot]), silences \(silences[slot]), \(troubles[slot])",
                    "delay \(delay(slot)), \(network.status(slot))")
            }
            return isWhole
        }
    }

    /// In milliseconds.
    func delay(_ slot: Int) -> Double { Double(inputs.delay(of: slot) ?? 0) / 1e6 }
}

/// Streams from several devices at the same time.
@Suite struct TimelineTests {
    /// Another device: its timestamps have nothing to do with those of the first one.
    private func device(
        _ number: UInt32, channels: Int = 1, ppm: Double = 0, later: Double = 0, jam: Double = 0
    ) -> TestTalker {
        TestTalker(channels: channels, ssrc: number, firstTimestamp: number &* 0x3579_BDF1, ppm: ppm).with {
            // Once per second everything is stuck for so many milliseconds, and then comes at once. At first
            // not: it has to be clear when its packets are punctual.
            $0.delay = { packet, second in
                let stuck = second < 4 ? 0 : max(0, jam - second.truncatingRemainder(dividingBy: 1) * 1000)
                // They still come one after the other.
                return 0.2 + later + stuck + Double(packet % 1000) * 1e-5
            }
        }
    }

    @Test(
        "Two devices, and the second one is later or stuck now and then: its own delay is enough",
        arguments: [(5, 0.5), (10, 2.5), (20, 7), (200, 150), (500, 300)], [3.0, 12])
    func twoDevices(_ pair: (delay: Int, jam: Double), later: Double) {
        let bench = InputsBench(
            [0: device(1), 1: device(2, later: later, jam: pair.jam)], on: [0: 0, 1: 1], delay: pair.delay)
        bench.run(4)
        bench.forget()
        bench.run(12)
        #expect(bench.areWhole(0, 1))
        for slot in 0...1 {
            #expect(abs(bench.delay(slot) - Double(pair.delay)) < 0.01, "\(bench.delay(slot))")
        }
    }

    @Test(
        "The second device has a much shorter delay of its own, and the first one is stuck for longer"
    )
    func ownDelays() {
        let bench = InputsBench(
            [0: device(1, jam: 60), 1: device(2, later: 3)], on: [0: 0, 1: 1], delay: 100, own: [1: 5])
        bench.run(4)
        bench.forget()
        bench.run(12)
        #expect(bench.areWhole(0, 1) && bench.delay(0) == 100 && bench.delay(1) == 5)
    }

    @Test(
        "16 channels of one device in two streams stay together to the sample, whatever is late",
        arguments: [
            (0.0, 0.0), (0.5, 0), (2, 3), (4.9, 1),
        ])
    func sameDevice(_ pair: (later: Double, jam: Double)) {
        let first = device(1, channels: 8)
        let second = device(1, channels: 8, later: pair.later, jam: pair.jam).with { $0.ssrc = 7 }
        let bench = InputsBench([0: first, 1: second], on: [0: 0, 1: 0], delay: 20)
        // The second one only comes when the first one already plays.
        bench.network.talkers[1]!.isOn = false
        bench.run(3)
        bench.forget()
        bench.network.talkers[1]!.isOn = true
        bench.run(3)
        #expect(bench.areWhole(0), "The first one has noticed something")
        bench.forget(record: 8)
        bench.run(6)
        #expect(bench.areWhole(0, 1) && bench.delay(0) == 20)
        for channel in 0..<8 {
            let (one, other) = (bench.heard[channel]!, bench.heard[8 + channel]!)
            #expect(one == other && one.max()! > 0.05, "\(channel)")
        }
    }

    @Test(
        "Two streams of one device arrive too far apart: each of them lies where it arrives",
        arguments: [(20, 6.0), (20, 14), (4, 3)])
    func tooFarApart(_ pair: (delay: Int, later: Double)) {
        let second = device(1, later: pair.later).with { $0.ssrc = 7 }
        let bench = InputsBench([0: device(1), 1: second], on: [0: 0, 1: 0], delay: pair.delay)
        bench.run(4)
        bench.forget()
        bench.run(6)
        #expect(bench.areWhole(0, 1) && bench.network.status(1).hasOwnTime)
    }

    @Test("One device goes and comes back, again and again. The other one never notices", arguments: [
        (5, false), (20, false), (200, false), (5, true), (20, true), (200, true),
    ])
    func comesAndGoes(_ pair: (delay: Int, isSameDevice: Bool)) {
        let second = pair.isSameDevice ? device(1, later: 0.3).with { $0.ssrc = 7 } : device(2, later: 3)
        let bench = InputsBench(
            [0: device(1), 1: second], on: [0: 0, 1: pair.isSameDevice ? 0 : 1], delay: pair.delay)
        bench.run(4)
        bench.forget()
        for isOn in [false, true, false, true] {
            bench.network.talkers[1]!.isOn = isOn
            bench.run(3)
            #expect(bench.areWhole(0), "\(isOn)")
            #expect(isOn == (bench.network.state(1) == .playing) && bench.delay(0) == Double(pair.delay))
        }
        bench.forget()
        bench.run(2)
        #expect(bench.areWhole(1))
    }

    @Test(
        "Two devices with clocks of different speed for a quarter of an hour, and a card with a third one"
    )
    func differentClocks() {
        let bench = InputsBench(
            [0: device(1, ppm: 80), 1: device(2, ppm: -80, later: 3)], on: [0: 0, 1: 1], delay: 10, ppm: 30)
        bench.run(4)
        bench.forget()
        bench.run(900)
        #expect(bench.areWhole(0, 1))
        // In that time they have drifted this far apart.
        print("Two devices 160 ppm apart: \(900 * 0.16) ms after a quarter of an hour, nothing missing")
        #expect(bench.network.status(0).drifts == 0 && bench.network.status(1).drifts == 0)
    }

    @Test("On the same timeline by mistake: whoever drifts away says so") func drifts() {
        let bench = InputsBench([0: device(1, ppm: 80), 1: device(1, ppm: -80)], on: [0: 0, 1: 0], delay: 20)
        bench.run(120)
        #expect(bench.network.status(0).drifts + bench.network.status(1).drifts > 0)
        // Both of them are late for a while: nobody has drifted away from anybody.
        let late: @Sendable (Int, Double) -> Double? = { $1 > 4 && $1 < 9 ? 60 : 0.2 }
        let jammed = InputsBench(
            [0: device(1).with { $0.delay = late }, 1: device(1).with { ($0.ssrc, $0.delay) = (7, late) }],
            on: [0: 0, 1: 0], delay: 20)
        jammed.run(15)
        #expect(jammed.network.status(0).drifts == 0 && jammed.network.status(1).drifts == 0)
        // Alone nobody can drift away.
        let alone = InputsBench([0: device(1, ppm: 280)], on: [0: 0], delay: 20, ppm: -280)
        alone.run(120)
        #expect(alone.network.status(0).drifts == 0)
    }

    @Test("A stream moves to another timeline and back. Nothing old is ever heard, and the others play on")
    func moves() {
        let bench = InputsBench(
            [0: device(1), 1: device(1).with { $0.ssrc = 7 }], on: [0: 0, 1: 0], delay: 10)
        bench.run(3)
        bench.forget()
        for (round, timeline) in [3, 0, 3, 0].enumerated() {
            // As the engine does it: first the inputs, then the receiver.
            bench.inputs.use([1: timeline])
            let lanes = [
                StreamInputs.Lane(first: 0, channels: 1),
                StreamInputs.Lane(first: 8, channels: 1, timeline: timeline),
            ]
            let now = Int64(round) * FrameTime.second
            #expect(!bench.inputs.arrange(lanes + Array(repeating: nil, count: 6), at: now))
            bench.network.receiver.expect(nil, in: 1, on: timeline)
            bench.network.receiver.expect(l24(1), in: 1, on: timeline)
            bench.run(0.1)
            #expect(bench.inputs.arrange(lanes + Array(repeating: nil, count: 6), at: now + 100_000_000))
            bench.run(3)
            #expect(bench.areWhole(0))
            // It fades out and in again.
            #expect(bench.largestStep[1] <= gentleStep(440, level: 0.5) * 1.1, "\(bench.largestStep)")
            #expect(bench.silences[1] > 0 && bench.network.state(1) == .playing)
            bench.forget()
            bench.run(1)
            #expect(bench.areWhole(1))
            bench.forget()
        }
    }

    /// In real time, with real threads: whoever looks for data races finds them here.
    @Test("Streams come, move and go while the network writes and the card reads") func inRealTime() {
        let inputs = StreamInputs(channels: 32)
        nonisolated(unsafe) let bench = ReceiverBench(
            (0..<4).reduce(into: [:]) { $0[$1] = device(UInt32($1) + 1) })
        let isDone = Counter(0)
        let network = Thread {
            bench.onBlock = { block in inputs.take(SoundBlock(block, of: bench.receiver)) }
            var round = 0
            while isDone.value == 0 {
                bench.run(0.001)
                round += 1
                // Its own thread adopts what somebody has decided.
                if round % 40 == 0 {
                    let slot = round / 40 % 4
                    bench.receiver.expect(l24(1), in: slot, on: Int(inputs.takeTroubles().count + round) % 8)
                }
                usleep(100)
            }
            isDone.value += 1
        }
        let card = Thread {
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: 32 * 64)
            var time = bench.beginning
            while isDone.value == 0 {
                samples.update(repeating: 77, count: 32 * 64)
                inputs.render(frames: 64, at: time) { (samples + $0 * 64, 1) }
                // Every input is always filled, by somebody or with silence.
                for i in 0..<32 * 64 where samples[i] == 77 { Issue.record("Input \(i / 64) was left out") }
                time += 1_333_333
                usleep(130)
            }
            samples.deallocate()
            isDone.value += 1
        }
        network.start()
        card.start()
        var random = SeededRandom(3)
        for round in 0..<400 {
            var lanes = [StreamInputs.Lane?](repeating: nil, count: 8)
            for slot in 0..<4 where Int.random(in: 0..<4, using: &random) > 0 {
                let timeline = Int.random(in: 0..<8, using: &random)
                inputs.use([slot: timeline])
                lanes[slot] = StreamInputs.Lane(
                    first: slot * 8, channels: Int.random(in: 1...8, using: &random),
                    delay: Bool.random(using: &random) ? nil : Int.random(in: 3...500, using: &random),
                    timeline: timeline)
            }
            _ = inputs.arrange(lanes, at: Int64(round) * 30 * FrameTime.millisecond)
            inputs.setDelay(3 + round % 60)
            usleep(2000)
        }
        isDone.value = 1
        while isDone.value < 3 { usleep(1000) }
    }

    // MARK: - Who belongs together

    private func stream(_ entry: AnnouncementList.Entry, _ incoming: inout Incoming) throws {
        try incoming.add(entry, .test(channels: 64))
    }

    @Test("The same device or the same network clock: one timeline. Everybody else has one of his own")
    func whoBelongsTogether() throws {
        let clock = "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-01:0"
        var incoming = Incoming()
        for (i, (source, clock)) in [
            ("192.0.2.50", nil), ("192.0.2.50", nil), ("192.0.2.51", nil), ("192.0.2.52", clock),
            ("192.0.2.53", clock), ("192.0.2.54", clock + "1"),
        ].enumerated() as EnumeratedSequence<[(String, String?)]> {
            try stream(found("S\(i)", "239.69.40.\(i + 1)", source: source, clock: clock), &incoming)
        }
        try incoming.add(
            "Hand", group: "239.69.42.1", port: 5004, format: .l24, channels: 1, .test(channels: 64))
        try incoming.add(
            "Hand", group: "239.69.42.2", port: 5004, format: .l24, channels: 1, .test(channels: 64))
        var timelines = Timelines()
        timelines.arrange(incoming.streams, [:])
        #expect(timelines.timelines == [0: 0, 1: 0, 2: 1, 3: 2, 4: 2, 5: 3, 6: 4, 7: 5])
        // The packets of the first one that was entered by hand come from the second device, and those of the
        // other one from a new one. That shows before they play.
        let hands = [
            6: ReceptionReport(source: address("192.0.2.51")),
            7: ReceptionReport(source: address("192.0.2.60")),
        ]
        timelines.arrange(incoming.streams, hands)
        #expect(timelines.timelines[6] == 1 && Set(timelines.timelines.values).count == 5)
        let before = timelines.timelines
        // Somebody removes the first one of a device. The other one stays where it is, and so does everybody
        // else.
        incoming.remove(0)
        timelines.arrange(incoming.streams, hands)
        #expect(timelines.timelines == before.filter { $0.key != 0 })
        incoming.remove(1)
        try stream(found("New", "239.69.50.1", source: "192.0.2.70"), &incoming)
        timelines.arrange(incoming.streams, hands)
        #expect(timelines.timelines[0] == 0)
    }

    @Test("Whoever plays is never moved. Whoever has drifted away gets a timeline of its own")
    func staysAndStrays() throws {
        var incoming = Incoming()
        for i in 0..<3 { try stream(found("S\(i)", "239.69.40.\(i + 1)"), &incoming) }
        var timelines = Timelines()
        timelines.arrange(incoming.streams, [:])
        // It has another clock now, and plays. Then it is silent for a moment.
        var changed = incoming
        var new = incoming.streams[1]
        new.announced?.clock = "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-01:0"
        changed.replace(incoming.streams[1], with: new)
        timelines.arrange(changed.streams, [1: ReceptionReport(plays: true)])
        #expect(timelines.timelines == [0: 0, 1: 0, 2: 0])
        timelines.arrange(changed.streams, [:])
        #expect(timelines.timelines == [0: 0, 1: 1, 2: 0])
        timelines.arrange(changed.streams, [2: ReceptionReport(hasDrifted: true)])
        #expect(timelines.timelines == [0: 0, 1: 1, 2: 2])
        // Later nobody says that any more, but it stays there.
        for plays in [true, false] {
            timelines.arrange(changed.streams, [2: ReceptionReport(plays: plays)])
            #expect(timelines.timelines == [0: 0, 1: 1, 2: 2])
        }
        // Another stream in the same slot begins from the start.
        changed.remove(2)
        try stream(found("New", "239.69.50.1"), &changed)
        timelines.arrange(changed.streams, [:])
        #expect(timelines.timelines == [0: 0, 1: 1, 2: 0])
    }

    @Test("They wait for each other as long as the shortest delay allows") func timing() {
        for (delays, frames, patience, closeness) in [
            ([10], 128, 1.93, 5.0), ([20], 256, 4.73, 5), ([3], 32, 0.5, 1.5), ([200, 5], 64, 0.53, 2.5),
            ([200], 256, 112.73, 5), ([500], 256, 250, 5), ([], 128, 1.93, 5),
        ] {
            let timing = SoundDelay.timing(delays, cardFrames: frames)
            #expect(abs(Double(timing.patience) / 1e6 - patience) < 0.001, "\(delays): \(timing.patience)")
            #expect(Double(timing.closeness) / 1e6 == closeness)
        }
    }
}
