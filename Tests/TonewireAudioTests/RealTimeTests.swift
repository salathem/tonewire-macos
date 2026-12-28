// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireCore
@testable import TonewireNet

/// A receiver that has just played all 64 channels. Its last block can be given to a card again and again, with
/// another time.
private final class FullReceiver {
    private let bench: ReceiverBench

    init() {
        let talkers = (0..<8).map { ($0, TestTalker(ssrc: UInt32($0 + 1))) }
        bench = ReceiverBench(Dictionary(uniqueKeysWithValues: talkers))
        bench.run(1.5)
        precondition(bench.blocks.last?.audible == 0xFF)
    }

    /// `audible`: one bit for every slot.
    func give(to card: NetworkToCard, at time: Int64, now: Int64, audible: UInt8 = 0xFF) {
        card.take(SoundBlock(Receiver.Block(time: time, audible: audible), of: bench.receiver), now: now)
    }
}

/// What the threads of the network and of the cards must keep to.
@Suite(.serialized) struct RealTimeTests {
    private static let begin = 1000 * FrameTime.second
    private static func time(_ frame: Int, _ rate: Double) -> Int64 { begin + Int64(Double(frame) / rate * 1e9) }

    // MARK: - Memory

    /// Everything that can happen while it runs: dropouts, pauses, another delay, other connections, nonsense.
    @Test("Architecture: from the network to a card without allocating memory",
          .disabled(if: hasThreadSanitizer, "It allocates memory of its own"), arguments: [48_000.0, 192_000])
    func networkToCardNeverAllocates(rate: Double) {
        let receiver = FullReceiver()
        let card = NetworkToCard(rate: rate, channels: 64)!
        for channel in 0..<64 { card.connect(NetworkChannel(channel), to: channel) }
        let room = UnsafeMutablePointer<Float>.allocate(capacity: 64 * 4096)
        defer { room.deallocate() }
        var (allocations, read, playing) = (0, 0, 0)
        for block in 0..<4000 {
            let now = Self.time(block * 48, 48_000)
            allocations += AllocationCounter.count {
                // Missing for a moment, and then for a long time.
                let isMissing = block % 1000 > 500 && block % 1000 < 520 || (2600..<3300).contains(block)
                if !isMissing { receiver.give(to: card, at: now, now: now, audible: block % 700 < 100 ? 0x5F : 0xFF) }
                while Self.time(read + 64, rate) <= now {
                    // The card stands still for a moment.
                    if !(3500..<3510).contains(block) {
                        card.render(frames: 64, at: Self.time(read, rate), now: now) { (room + $0, 64) }
                    }
                    read += 64
                }
                switch block % 331 {
                case 40: card.minimumDelay = Int64(block % 7) * 10 * FrameTime.millisecond
                case 80: card.connect(nil, to: 5)
                case 90: card.connect(NetworkChannel(slot: 1, channel: block % 8), to: 5)
                case 120 where block > 3700: card.render(frames: 5000, at: 0, now: now) { _ in nil }
                case 130: _ = card.takePeak(of: NetworkChannel(slot: 1, channel: 1)!)
                default: break
                }
                if card.bridge.status(at: now).isPlaying { playing += 1 }
            }
        }
        #expect(allocations == 0 && playing > 1500 && card.bridge.status(at: 0).dropouts >= 3, "\(playing)")
    }

    @Test("Architecture: from a card to the network without allocating memory",
          .disabled(if: hasThreadSanitizer, "It allocates memory of its own"), arguments: [44_100.0, 192_000])
    func cardToNetworkNeverAllocates(rate: Double) {
        let card = CardToNetwork(rate: rate, channels: 16)!
        for index in 0..<64 { card.connect(index % 16, to: NetworkChannel(index)!) }
        let sources = (0..<8).map { card.source(for: $0)! }
        let sound = UnsafeMutablePointer<Float>.allocate(capacity: 16 * 256)
        for i in 0..<16 * 256 { sound[i] = Float(0.4 * sin(Double(i / 16) * .pi / 32)) }
        let wrong = UnsafeMutablePointer<Float>.allocate(capacity: 256)
        wrong.initialize(repeating: .nan, count: 256)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 48)
        samples.initialize(repeating: 0, count: 8 * 48)
        defer { sound.deallocate(); wrong.deallocate(); samples.deallocate() }
        var (allocations, written, playing) = (0, 0, 0)
        for block in 1..<4000 {
            let now = Self.time(block * 48, 48_000)
            allocations += AllocationCounter.count {
                while Self.time(written + 256, rate) <= now {
                    let isMissing = block % 1000 > 500 && block % 1000 < 520 || (2600..<3300).contains(block)
                    if !isMissing {
                        card.take(frames: 256, at: Self.time(written, rate), now: now) { channel in
                            channel == 3 && block % 200 < 20 ? (UnsafePointer(wrong), 1)
                                : channel == 4 && block % 300 < 30 ? nil : (UnsafePointer(sound + channel), 16)
                        }
                    }
                    written += 256
                }
                if block % 331 == 40 { card.minimumDelay = Int64(block % 7) * 10 * FrameTime.millisecond }
                if block % 331 == 80 { card.connect(block % 16, to: NetworkChannel(5)!) }
                for slot in 0..<8 where slot != 2 || block % 400 < 200 {
                    let time = now - FrameTime.millisecond
                    let outgoing = OutgoingBlock(time: time, channels: 8, samples: samples)
                    // Through the source, as the sender does it.
                    _ = sources[slot].fill(outgoing)
                }
                _ = card.takePeak(of: NetworkChannel(3)!)
                if card.bridge.status(at: HostClock.now).isPlaying { playing += 1 }
            }
        }
        #expect(allocations == 0 && playing > 1500 && card.status.dropouts >= 3, "\(allocations), \(playing)")
    }

    // MARK: - Work

    /// How much of a core it needs, both sides together, if it works as fast as it can.
    @Test("How much of one core it takes", .disabled(if: hasThreadSanitizer, "Everything is about ten times slower"))
    func load() async {
        let receiver = FullReceiver()
        nonisolated(unsafe) let given = receiver
        for rate in [48_000.0, 96_000] {
            let card = NetworkToCard(rate: rate, channels: 64)!
            for channel in 0..<64 { card.connect(NetworkChannel(channel), to: channel) }
            let share = await Self.measure {
                nonisolated(unsafe) let room = UnsafeMutablePointer<Float>.allocate(capacity: 64 * 64)
                var read = 0
                return { block in
                    let now = Self.time(block * 48, 48_000)
                    given.give(to: card, at: now, now: now)
                    while Self.time(read + 64, rate) <= now {
                        card.render(frames: 64, at: Self.time(read, rate), now: now) { (room + $0 * 64, 1) }
                        read += 64
                    }
                }
            }
            let status = card.bridge.status(at: 0)
            #expect(status.dropouts == 0 && status.isPlaying)
            let percent = (share * 100).text(2)
            print("Load: 64 channels from the network to a card with \(Int(rate)) Hz: \(percent) % of a core")
            #expect(share < 0.25)
        }
        for rate in [48_000.0, 96_000, 192_000] {
            let card = CardToNetwork(rate: rate, channels: 16)!
            for index in 0..<16 { card.connect(index, to: NetworkChannel(index)!) }
            let share = await Self.measure {
                nonisolated(unsafe) let sound = UnsafeMutablePointer<Float>.allocate(capacity: 64 * 16)
                sound.initialize(repeating: 0.1, count: 64 * 16)
                nonisolated(unsafe) let samples = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 48)
                samples.initialize(repeating: 0, count: 8 * 48)
                var written = 0
                return { block in
                    let now = Self.time(block * 48, 48_000)
                    while Self.time(written + 64, rate) <= now {
                        card.take(frames: 64, at: Self.time(written, rate), now: now) {
                            (UnsafePointer(sound + $0 * 64), 1)
                        }
                        written += 64
                    }
                    for slot in 0..<2 {
                        let outgoing = OutgoingBlock(time: now - 1_000_000, channels: 8, samples: samples)
                        _ = card.fill(outgoing, slot, now: now)
                    }
                }
            }
            let status = card.bridge.status(at: 0)
            #expect(status.dropouts == 0 && status.isPlaying)
            let percent = (share * 100).text(2)
            print("Load: 16 channels from a card with \(Int(rate)) Hz to the network: \(percent) % of a core")
            #expect(share < 0.25)
        }
    }

    /// Does the work of ten seconds as fast as it can, after one that does not count. The result is the share of the
    /// time. `prepare` gives what is to be done for every millisecond.
    private static func measure(_ prepare: @escaping @Sendable () -> (Int) -> Void) async -> Double {
        await withCheckedContinuation { done in
            let error = startThread("Load", isRealTime: false) {
                let work = prepare()
                for block in 1...1000 { work(block) }
                let begin = HostClock.now
                for block in 1001...11_000 { work(block) }
                done.resume(returning: Double(HostClock.now - begin) / 10e9)
            }
            precondition(error == 0)
        }
    }

    // MARK: - Threads

    /// A thread that does something for every block of a device, on time.
    private static func device(
        _ name: StaticString, rate: Double, frames: Int, until isOver: borrowing Atomic<Bool>,
        _ work: (_ block: Int, _ time: Int64) -> Void
    ) {
        let begin = HostClock.now
        var block = 0
        while !isOver.load(ordering: .relaxed) {
            let length = Double(frames) / rate * 1e9
            mach_wait_until(HostClock.ticks(at: begin + Int64(Double(block + 1) * length)))
            work(block, begin + Int64(Double(block) * length))
            block += 1
        }
    }

    private final class Stage: Sendable {
        let isOver = Atomic(false)
        let running = Atomic(0)
        let toCard = NetworkToCard(rate: 96_000, channels: 8)!
        let toNetwork = CardToNetwork(rate: 44_100, channels: 8)!
        /// So often a sample was no sound that could be right.
        let wrong = Atomic(0)

        func start(_ name: StaticString, _ work: @escaping @Sendable (Stage) -> Void) {
            running.add(1, ordering: .relaxed)
            let error = startThread(name, isRealTime: true) { [self] in
                work(self)
                running.subtract(1, ordering: .releasing)
            }
            precondition(error == 0)
        }

        /// Nothing that goes in is louder than 0.5. As it jumps, the filter goes a little above that.
        func check(_ samples: UnsafeMutablePointer<Float>, _ count: Int) {
            for i in 0..<count where !(abs(samples[i]) < 0.7) { wrong.add(1, ordering: .relaxed) }
        }
    }

    /// Real threads: the network, two cards, the sender, and somebody who changes everything all the time. With
    /// `--sanitize=thread` every data race shows here.
    @Test("Architecture: both sides, and everybody who changes something") func manyThreads() async {
        let stage = Stage()
        nonisolated(unsafe) let receiver = FullReceiver()
        stage.start("Network") { stage in
            Self.device("Network", rate: 48_000, frames: 48, until: stage.isOver) { block, time in
                // A pause every now and then.
                if block % 1500 < 1400 { receiver.give(to: stage.toCard, at: time, now: HostClock.now) }
            }
        }
        stage.start("Card that plays") { stage in
            let room = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 128)
            defer { room.deallocate() }
            Self.device("Card that plays", rate: 96_000, frames: 128, until: stage.isOver) { _, time in
                stage.toCard.render(frames: 128, at: time) { (room + $0, 8) }
                stage.check(room, 8 * 128)
            }
        }
        stage.start("Card that records") { stage in
            let sound = UnsafeMutablePointer<Float>.allocate(capacity: 256)
            defer { sound.deallocate() }
            Self.device("Card that records", rate: 44_100, frames: 256, until: stage.isOver) { block, time in
                for i in 0..<256 { sound[i] = Float(0.5 * sin(Double(block * 256 + i) * 0.1)) }
                if block % 100 == 50 { sound[7] = .nan }
                stage.toNetwork.take(frames: 256, at: time) { channel in
                    channel == 5 && block % 50 < 10 ? nil : (UnsafePointer(sound), 1)
                }
            }
        }
        stage.start("Sender") { stage in
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: 8 * 48)
            samples.initialize(repeating: 0, count: 8 * 48)
            defer { samples.deallocate() }
            let sources = (0..<2).map { stage.toNetwork.source(for: $0)! }
            Self.device("Sender", rate: 48_000, frames: 48, until: stage.isOver) { _, time in
                for source in sources {
                    _ = source.fill(OutgoingBlock(time: time, channels: 8, samples: samples))
                    stage.check(samples, 8 * 48)
                }
            }
        }
        // Another one who asks for the same sound at the same time, although nobody should.
        stage.start("Second sender") { stage in
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: 48)
            samples.initialize(repeating: 0, count: 48)
            defer { samples.deallocate() }
            let source = stage.toNetwork.source(for: 7)!
            while !stage.isOver.load(ordering: .relaxed) {
                usleep(130_000)
                _ = source.fill(OutgoingBlock(time: HostClock.now, channels: 1, samples: samples))
                stage.check(samples, 48)
            }
        }
        var (played, sent) = (false, false)
        for round in 0..<3000 {
            for channel in 0..<8 {
                stage.toCard.connect(NetworkChannel((round / 8 + channel) % 65), to: channel)
                stage.toNetwork.connect((round / 8 + channel) % 9, to: NetworkChannel(channel)!)
            }
            if round % 500 == 250 {
                stage.toCard.minimumDelay = Int64(round % 3) * 15_000_000
                stage.toNetwork.minimumDelay = Int64(round % 4) * 12_000_000
            }
            (played, sent) = (played || stage.toCard.status.isPlaying, sent || stage.toNetwork.status.isPlaying)
            _ = stage.toCard.takePeak(of: NetworkChannel(round % 64)!)
            _ = stage.toNetwork.takePeak(of: NetworkChannel(3)!)
            try? await Task.sleep(for: .milliseconds(2))
        }
        stage.isOver.store(true, ordering: .relaxed)
        while stage.running.load(ordering: .acquiring) > 0 { try? await Task.sleep(for: .milliseconds(5)) }
        print("Threads: \(stage.toCard.status.dropouts) and \(stage.toNetwork.status.dropouts) dropouts")
        #expect(played && sent && stage.wrong.load(ordering: .relaxed) == 0)
    }
}

/// What is in the source, because a test can only see what happens.
@Suite struct SourceTests {
    /// These have a thread of their own and may wait, but never on the way of the sound. What they may do with
    /// a card is in another test, see `AudioDeviceClockTests`.
    private static let apart = ["AudioDeviceClock.swift", "CuePlayer.swift", "OutputDevices.swift"]

    @Test("Architecture: it opens no card and sends nothing") func onlyCalculates() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/TonewireAudio").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(files.count >= 8)
        for file in files where !Self.apart.contains(file.lastPathComponent) {
            // It fills the blocks of Core Audio, so it knows what they look like. All the rest holds for it
            // too.
            let knowsBlocks = file.lastPathComponent == "CueSound.swift"
            let modules = ["Darwin", "Synchronization", "TonewireCore", "TonewireNet"]
            let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            for line in code where line.contains("import ") {
                let module = line.split(separator: " ").last.map(String.init) ?? ""
                #expect(modules.contains(module) || knowsBlocks && module == "CoreAudio", "\(file)")
            }
            let all = code.joined(separator: "\n")
            let card = /\b(Audio(Device|Object|Unit|Component|Queue)\w*|AVAudio\w*|dlopen)/
            let sending = /\b(StreamSender|SendSocket|send\w*\()/
            let waiting = /\b(Mutex|usleep|\w*_wait\w*|(unl|l|withL)ock\w*\()/
            let isFine = all.firstMatch(of: card) == nil && all.firstMatch(of: sending) == nil
                && all.firstMatch(of: waiting) == nil
            #expect(isFine, "\(file.lastPathComponent)")
        }
    }
}
