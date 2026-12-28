// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Synchronization
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireApp
@testable import TonewireAudio
@testable import TonewireEngine
@testable import TonewireNet

/// Headphones that do not exist. They remember what was heard last, in both ears.
private struct Headphones: OutputDevices {
    final class Ears: Sendable {
        private let levels = InlineArray<2, Atomic<UInt32>> { _ in Atomic(0) }
        let openings = Atomic(0)
        func hear(_ level: Float, in ear: Int) { levels[ear].store(level.bitPattern, ordering: .relaxed) }
        var last: [Float] { (0..<2).map { Float(bitPattern: levels[$0].load(ordering: .relaxed)) } }
        /// Both hear the same, and it is this.
        func hear(_ level: Float) -> Bool { last.allSatisfy { abs($0 - level) <= 0.01 * level + 1e-6 } }
    }
    let ears = Ears()

    func all(for _: OutputPurpose) -> [AudioDeviceClock.Device] { [.init(uid: "one", name: "Headphones")] }
    func open(
        _: String, for _: OutputPurpose, _ make: (_ rate: Double) -> (any OutputBlocks)?
    ) throws(OutputFailure) -> any OpenOutput {
        guard let blocks = make(48_000) else { throw OutputFailure(number: 1) }
        ears.openings.add(1, ordering: .relaxed)
        return Opened(blocks, ears)
    }

    private final class Opened: OpenOutput {
        private final class Flag: Sendable { let isSet = Atomic(false) }
        private let isClosing = Flag()
        let rate: Double? = 48_000

        init(_ blocks: any OutputBlocks, _ ears: Ears) {
            precondition(startThread("Pretended headphones", isRealTime: true) { [isClosing] in
                let samples = UnsafeMutablePointer<Float>.allocate(capacity: 480 * 2)
                let list = AudioBufferList.allocate(maximumBuffers: 1)
                list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 480 * 8, mData: samples)
                let begin = HostClock.now
                var frame: Int64 = 0
                while !isClosing.isSet.load(ordering: .relaxed) {
                    // The card asks a little before the block is heard.
                    let time = begin + FrameTime.duration(ofFrames: frame)
                    mach_wait_until(HostClock.ticks(at: time - 5 * FrameTime.millisecond))
                    samples.update(repeating: 0, count: 480 * 2)
                    var stamp = AudioTimeStamp()
                    (stamp.mSampleTime, stamp.mHostTime) = (Double(frame), HostClock.ticks(at: time))
                    stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
                    blocks.play(list, at: stamp)
                    for ear in 0..<2 { ears.hear(samples[479 * 2 + ear], in: ear) }
                    frame += 480
                }
                free(list.unsafeMutablePointer)
                samples.deallocate()
            } == 0)
        }
        func close() { isClosing.isSet.store(true, ordering: .relaxed) }
    }
}

/// From the button in the window to the headphones, through two whole engines and packets on the loopback.
extension RoundTripTests {
    @MainActor
    @Test("Whoever presses hears exactly this channel, sent or received, and nobody else notices it")
    func listening() throws {
        let network = LoopbackNetwork()
        network.startClock()
        let phones = Headphones()
        let cue = SystemCue(CuePlayer(uid: nil, phones), DeviceList { phones.all(for: .listening) })
        // Every channel on both sides has a value of its own, and none is as loud as the limit.
        func sent(_ channel: Int) -> Float { Float(channel) / 20 }
        func received(_ channel: Int) -> Float { Float(CardThread.value(channel - 1)) }
        let here = try Computer(network, "Here", group: 100, channels: 8, cue: cue) { channel, _ in
            Float(channel + 1) / 20
        }
        let there = try Computer(network, "There", group: 1, channels: 8)
        let streams = [100, 1].map { Listener(address(LoopbackNetwork.group($0)), network.port) }
        defer {
            [here, there].forEach { $0.end() }
            streams.forEach { $0.stop() }
            network.close()
        }
        let memory = PretendedMemory()
        memory.hasAskedAboutLogin = true
        let model = AppModel(
            here.engine, login: PretendedLogin(), memory: memory, cue: cue, findInterfaces: { [] })
        try here.choose(["There"])
        #expect(until { here.states == [.playing] && here.engine.report.isSending })
        #expect(until { here.thread.isRight(for: 0.2) })
        usleep(500_000)

        /// The window looks fifty times per second, until this is true and stays so for a third of a second.
        func stays(_ isTrue: () -> Bool) -> Bool {
            var steady = 0
            let end = HostClock.now + 5 * FrameTime.second
            while HostClock.now < end, steady < 16 {
                model.look(after: 0.02)
                usleep(20_000)
                steady = isTrue() ? steady + 1 : 0
            }
            return steady >= 16
        }
        func gaps() -> Int? {
            let (out, into) = (here.card.now.toNetwork?.status, here.card.now.fromNetwork?.shared(0).status)
            guard let out, let into, out.isPlaying, into.isPlaying else { return nil }
            return out.dropouts + into.dropouts
        }
        let before = gaps()
        streams.forEach { $0.forget() }
        here.thread.startChecking()

        // Nothing is chosen: it says so, and opens nothing.
        model.press(.receiving, 1)
        #expect(model.cueProblem == "listenChooseFirst" && model.heard == nil && cue.status == .noDevice)
        model.letGo(.receiving, 1)
        #expect(phones.ears.openings.load(ordering: .relaxed) == 0)

        model.cueDevice = "one"
        for (volume, factor) in [(-20.0, Float(0.1)), (0, 1)] {
            model.cueVolume = volume
            for channel in [1, 4, 8] {
                for (side, level) in [(Side.receiving, received(channel)), (.sending, sent(channel))] {
                    model.press(side, channel)
                    let isHeard = stays { model.cueState == .playing && phones.ears.hear(level * factor) }
                    #expect(isHeard, "\(side) \(channel), \(volume) dB: \(phones.ears.last), \(cue.status)")
                    model.letGo(side, channel)
                    #expect(
                        stays { phones.ears.last == [0, 0] && cue.status == .silent }, "\(side) \(channel)")
                }
            }
        }
        // From one to the next without letting go in between.
        model.press(.receiving, 2)
        model.press(.sending, 6)
        #expect(stays { phones.ears.hear(sent(6)) }, "\(phones.ears.last)")
        model.releaseCue()

        // Nobody else has noticed any of it: no sample on the card, and no packet in either direction.
        let (wrong, frames) = here.thread.endChecking()
        typealias Numbers = (sequence: UInt16, timestamp: UInt32)
        let packets: [[Numbers]] = streams.map { stream in
            stream.all.compactMap { bytes -> Numbers? in
                bytes.withUnsafeBytes { RTPPacket($0) }.map { ($0.sequenceNumber, $0.timestamp) }
            }
        }
        let jumps: [Int] = packets.map { all in
            all.indices.dropFirst().count { i in
                let (old, new) = (all[i - 1], all[i])
                return new.sequence != old.sequence &+ 1 || new.timestamp != old.timestamp &+ 48
            }
        }
        let after = gaps()
        print("""
            Listened to 13 channels: \(frames) frames on the card, \(wrong) wrong samples, gaps \
            \(before ?? -1) and \(after ?? -1), packets \(packets.map { $0.count }), jumps \(jumps)
            """)
        #expect(wrong == 0 && frames > 5 * 48_000 && before != nil && after == before)
        #expect(jumps == [0, 0] && packets.allSatisfy { $0.count > 5000 })
        for (stream, value) in zip(streams, [sent, received]) {
            for channel in [1, 8] {
                let samples = stream.samples(of: channel - 1, 8)
                #expect(samples.allSatisfy { abs($0 - Double(value(channel))) < 1e-4 }, "\(channel)")
            }
        }
        let report = here.engine.report.incoming[0]
        #expect(report.lost == 0 && report.late == 0)
    }
}
