// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireAudio

/// Two devices with clocks of their own and a `ClockBridge` between them, in artificial time. What the writer
/// records depends only on the time. All times are seconds from the beginning.
final class TwoClocks {
    let bridge: ClockBridge
    let rate, readerRate: Double
    /// How many frames each of them has at once. May change while it runs.
    var block, readerBlock: Int
    /// The clock of the writer is faster than the one of the reader by this many millionths.
    var ppm = 0.0
    /// How much later than its last frame a block arrives, in milliseconds. `nil`: never.
    var way: (_ time: Double) -> Double? = { _ in 0 }
    /// How much later than usual the reader asks, in milliseconds.
    var readerWay: (_ time: Double) -> Double = { _ in 0 }
    /// The reader plays its block so much later than it asks for it, in seconds. An output has that, an input does
    /// not.
    var ahead = 0.0
    var sound: (_ channel: Int, _ time: Double) -> Double = { _, time in 0.5 * sin(2 * .pi * 1000 * time) }
    /// `false`: neither of them knows a time. Then it counts when they come.
    var namesTimes = true
    /// `false`: nobody asks, and nothing is heard.
    var readerIsOn = true
    let outputs: Int
    /// By output.
    private(set) var heard: [[Float]]
    /// If somebody wants every block at once, it is not kept.
    var onBlock: ((_ output: Int, _ sound: [Float]) -> Void)?
    private(set) var time = 0.0

    private var frame = 0, readerFrame = 0
    private var underway: [(arrival: Double, frame: Int, frames: Int)] = []

    init(
        from rate: Double, channels: Int = 2, block: Int = 64, to readerRate: Double = 48_000, readerBlock: Int = 64,
        connect: [Int?] = [0, 1]
    ) {
        (self.rate, self.readerRate, self.block, self.readerBlock) = (rate, readerRate, block, readerBlock)
        bridge = ClockBridge(from: rate, channels: channels, to: readerRate)!
        outputs = connect.count
        heard = Array(repeating: [], count: outputs)
        self.connect(connect)
    }

    func connect(_ channels: [Int?]) {
        for (output, channel) in channels.enumerated() { bridge.patch.connect(channel, to: output) }
    }

    private func nanoseconds(_ time: Double) -> Int64 { 1_000_000_000_000 + Int64(time * 1e9) }
    var status: BufferStatus { bridge.status(at: nanoseconds(time)) }
    /// In milliseconds. 0: nothing is playing.
    var delay: Double { Double(status.delay ?? 0) / 1e6 }
    private var writerRate: Double { rate * (1 + ppm / 1e6) }

    func run(_ seconds: Double) {
        let end = time + seconds
        while time < end {
            // Everything that arrives until the reader asks for the next block.
            let begin = Double(readerFrame) / readerRate
            let done = Double(readerFrame + readerBlock) / readerRate
            time = max(time, done + readerWay(done) / 1000)
            while Double(frame + block) / writerRate <= time {
                let recorded = Double(frame + block) / writerRate
                if let way = way(recorded) {
                    underway.append((max(recorded + way / 1000, underway.last?.arrival ?? 0), frame, block))
                }
                frame += block
            }
            while let first = underway.first, first.arrival <= time {
                underway.removeFirst()
                write(first.frame, first.frames, at: first.arrival)
            }
            readerFrame += readerBlock
            read(at: begin)
        }
    }

    private func write(_ first: Int, _ frames: Int, at now: Double) {
        let begin = Double(first) / writerRate
        let time = namesTimes ? nanoseconds(begin) : 0
        guard bridge.ring.begin(frames: frames, time: time, now: nanoseconds(now)) else { return }
        for channel in 0..<bridge.ring.channels {
            let samples = (0..<frames).map { Float(sound(channel, begin + Double($0) / writerRate)) }
            bridge.ring.write(channel, from: samples, stride: 1)
        }
        bridge.ring.end()
    }

    private func read(at begin: Double) {
        var samples = [Float](repeating: 0, count: readerBlock)
        if readerIsOn {
            #expect(bridge.beginReading())
            let asked = namesTimes ? nanoseconds(begin + ahead) : 0
            bridge.find(frames: readerBlock, at: asked, now: nanoseconds(time))
        }
        for output in 0..<outputs {
            if readerIsOn { bridge.read(output, into: &samples, stride: 1) }
            if let onBlock { onBlock(output, samples) } else { heard[output] += samples }
        }
        if readerIsOn { bridge.endReading() }
    }

    /// What was heard in this output from that moment on.
    func after(_ seconds: Double, _ output: Int = 0) -> ArraySlice<Float> {
        heard[output][min(Int(seconds * readerRate), heard[output].count)...]
    }
}
