// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Synchronization
import Testing
import TonewireAudio
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// A sound card with 64 channels that does not exist: only a real-time thread with a clock of its own, 50
/// millionths too fast. All channels have the same sine at the same time, but each of them lies at another
/// height. So it shows at once if a channel ends up in the wrong place, or a frame too early or too late.
private final class LargeCard: Sendable {
    static let channels = 64
    static let (hertz, level) = (100.0, 0.3)
    static func height(_ channel: Int) -> Double { (Double(channel) - 31.5) / 64 * 1.2 }

    let toNetwork = CardToNetwork(rate: 48_000, channels: channels)!
    private let isOver = Atomic(false)

    init() {
        for channel in 0..<Self.channels {
            toNetwork.connect(channel, to: NetworkChannel(slot: channel / 8, channel: channel % 8)!)
        }
        run("Large card") { [self] in record() }
    }

    func stop() { isOver.store(true, ordering: .relaxed) }

    private func record() {
        let (frames, channels) = (512, Self.channels)
        let length = 1e9 / (48_000 * (1 + 50e-6))
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: channels * frames)
        defer { samples.deallocate() }
        let beginning = HostClock.now
        var frame = 0
        while !isOver.load(ordering: .relaxed) {
            for i in 0..<frames {
                let sine = Self.level * sin(2 * .pi * Self.hertz * Double(frame + i) / 48_000)
                for channel in 0..<channels {
                    samples[i * channels + channel] = Float(sine + Self.height(channel))
                }
            }
            let time = beginning + Int64(Double(frame) * length)
            frame += frames
            mach_wait_until(HostClock.ticks(at: beginning + Int64(Double(frame) * length)))
            toNetwork.take(frames: frames, at: time) { (UnsafePointer(samples + $0), channels) }
        }
    }
}

/// Measures the thread that sends, by standing between it and the sources.
private final class Stopwatch: Sendable {
    let thread = Atomic<UInt>(0)
    // Data races: only the thread that sends uses these two.
    private nonisolated(unsafe) var block: Int64 = 0
    private nonisolated(unsafe) var began: Int64 = 0
    /// Of the block before: from the beginning of the first stream to the last sound of the last one.
    private nonisolated(unsafe) var took: Int64 = 0
    let longest = Atomic<Int64>(0)
    let sum = Atomic<Int64>(0)
    let blocks = Atomic(0)

    struct Source: BlockSource {
        let inner: any BlockSource
        let watch: Stopwatch
        func fill(_ block: borrowing OutgoingBlock) -> Bool {
            watch.begin(block.time)
            defer { watch.end() }
            return inner.fill(block)
        }
    }

    private func begin(_ time: Int64) {
        guard time != block else { return }
        thread.store(AllocationCounter.currentThread, ordering: .relaxed)
        longest.max(took, ordering: .relaxed)
        sum.add(took, ordering: .relaxed)
        blocks.add(1, ordering: .relaxed)
        (block, began) = (time, HostClock.now)
    }

    private func end() { took = HostClock.now - began }

    func startOver() {
        longest.store(0, ordering: .relaxed)
        sum.store(0, ordering: .relaxed)
        blocks.store(0, ordering: .relaxed)
    }

    /// How long the thread has been calculating so far, the time in the system included, in nanoseconds.
    var used: UInt64 {
        guard let thread = pthread_t(bitPattern: thread.load(ordering: .relaxed)) else { return 0 }
        var info = thread_extended_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(pthread_mach_thread_np(thread), thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.pth_user_time + info.pth_system_time : 0
    }
}

/// How long this program has been calculating so far: on all cores, and on the fast ones only.
private struct Calculated {
    let all, fast: UInt64

    /// Fails if the system does not say. Otherwise all of it would look like slow cores, and they may take
    /// longer.
    static func now() throws -> Self {
        var info = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        try #require(result == 0 && info.ri_user_time > 0)
        return Self(
            all: info.ri_user_time + info.ri_system_time, fast: info.ri_user_ptime + info.ri_system_ptime)
    }

    /// How much of the time since then was on fast cores, from 0 to 1.
    static func onFastCores(since before: Self) throws -> Double {
        let now = try now()
        try #require(now.all > before.all)
        return min(1, Double(now.fast - before.fast) / Double(now.all - before.all))
    }
}

extension LoopbackTests {
    @Suite struct ManyChannelsTests {
        @Test("64 channels in eight streams: every one in its place, all of them together, nothing missing")
        func sixtyFourChannels() async throws {
            let clocks = LoopbackClocks([LoopbackClocks.Device(1, ahead: 1_798_761_600 * FrameTime.second)])
            let clock = clocks.follower()
            let port = Loopback.freePort()
            let groups = (0..<8).map { Loopback.audioGroup(51 + $0) }
            let (card, watch, witness) = (LargeCard(), Stopwatch(), Witness())
            let speaker = Speaker { $0.clock = clock }
            let ears = groups.map { Eavesdropper($0, port) }
            defer {
                clocks.stop(); clock.stop(); speaker.sender.stop(); card.stop(); witness.stop()
                ears.forEach { $0.stop() }
            }
            clock.start()
            for slot in 0..<8 {
                let source = try #require(card.toNetwork.source(for: slot))
                #expect(speaker.sender.begin(
                    .test(groups[slot], port, id: UInt64(slot), channels: 8),
                    from: Stopwatch.Source(inner: source, watch: watch)))
            }
            #expect(await until {
                speaker.sender.status.count { $1.pace == .network(clocks.name(0)) } == 8
                    && card.toNetwork.status.isPlaying
            })
            await pause(1)

            var (attempts, late, dropouts, lateness, cpu, onFastCores) = (0, 0.0, 0, Int64(0), 0.0, 0.0)
            var heard: [[Eavesdropper.Heard]] = []
            repeat {
                attempts += 1
                let before = card.toNetwork.status.dropouts
                (_, _) = (witness.takeLatest(), speaker.sender.status)
                ears.forEach { $0.forget() }
                watch.startOver()
                let (used, began, calculated) = (watch.used, HostClock.now, try Calculated.now())
                await pause(10)
                cpu = Double(watch.used - used) / Double(HostClock.now - began)
                onFastCores = try Calculated.onFastCores(since: calculated)
                lateness = speaker.sender.status.values.map(\.lateness).max() ?? 0
                await pause(0.1)
                heard = ears.map(\.all)
                late = witness.takeLatest()
                dropouts = card.toNetwork.status.dropouts - before
                // If this computer was too busy for real-time threads, that says nothing about us.
            } while (dropouts > 0 || lateness > 5 * FrameTime.millisecond) && late > 1 && attempts < 3

            // The same timestamps in all of them, one after the other without a gap.
            let stamps = heard.map { $0.compactMap(\.packet?.timestamp) }
            let first = try #require(stamps.compactMap(\.first).max { Int32(bitPattern: $0 &- $1) < 0 })
            let count = try #require(stamps.map { $0.count { Int32(bitPattern: $0 &- first) >= 0 } }.min())
            #expect(count > 9_900 && dropouts == 0)
            var sound: [[Double]] = []
            for (slot, all) in heard.enumerated() {
                let packets = all.drop { Int32(bitPattern: ($0.packet?.timestamp ?? 0) &- first) < 0 }
                    .prefix(count)
                #expect(packets.enumerated().allSatisfy { i, one in
                    one.packet?.timestamp == first &+ UInt32(48 * i)
                })
                #expect(packets.allSatisfy { $0.bytes.count == 12 + 48 * 8 * 3 }, "\(slot)")
                let samples = packets.flatMap { $0.samples() }
                for number in 0..<8 {
                    sound.append(channel(number, of: 8, samples).map { Double($0) / 8_388_608 })
                }
            }
            // Every channel has its own height, and besides that all of them are the same sine in the same
            // frame.
            let whole = sound[0].count / 480 * 480
            var (worstHeight, worstFrame) = (0.0, 0.0)
            let sine = sound[0].map { $0 - LargeCard.height(0) }
            for number in 0..<64 {
                let height = LargeCard.height(number)
                let mean = sound[number][..<whole].reduce(0, +) / Double(whole)
                worstHeight = max(worstHeight, abs(mean - height))
                for (one, other) in zip(sound[number], sine) {
                    worstFrame = max(worstFrame, abs(one - height - other))
                }
            }
            let step = zip(sine, sine.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
            let allowed = LargeCard.level * 2 * sin(.pi * LargeCard.hertz / 48_000) * 1.005
            #expect(worstHeight < 0.002 && worstFrame < 2e-6, "\(worstHeight) \(worstFrame)")
            #expect(step <= allowed && abs((sine.max() ?? 0) - LargeCard.level) < 0.001)
            // In the time of the clock, all of them.
            for all in heard {
                #expect(all.suffix(500).compactMap { clocks.lateness($0) }.sorted()[250] < 1)
            }
            let blocks = watch.blocks.load(ordering: .relaxed)
            let average = Double(watch.sum.load(ordering: .relaxed)) / Double(max(1, blocks)) / 1000
            let longest = Double(watch.longest.load(ordering: .relaxed)) / 1000
            print("""
                64 channels in eight streams: \(count) packets each, \(dropouts) dropouts; the thread that \
                sends calculates for \((cpu * 1000).text()) µs per millisecond, and this program was on fast \
                cores for \((onFastCores * 100).text()) % of its time; all eight streams take \
                \(average.text()) µs, at most \(longest.text()) µs; the last packet was up to \
                \((Double(lateness) / 1e6).text(2)) ms late; this computer was up to \(late.text(2)) ms \
                late; attempt \(attempts)
                """)
            // It has asked the system for 0.25 ms of every millisecond, and on a fast core it needs a third of
            // that. But macOS likes to run it on the efficient cores, where the same work takes up to five times
            // as long. Then it may take as long as its deadline, 0.5 ms. In between it depends on how much of the
            // time was on which cores.
            #expect(cpu < 1 / (onFastCores / 0.25 + (1 - onFastCores) / 0.5))
            // That is only the mean. A single millisecond may take longer, but nobody may have to wait for it: on
            // the efficient cores the last packet was up to 1.6 ms late. Not counted is how late this computer was
            // for everybody.
            #expect(Double(lateness) / 1e6 < 2 + late)
        }
    }
}
