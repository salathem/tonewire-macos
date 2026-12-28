// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Foundation
import Synchronization
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireNet

/// The buffers of a card, as Core Audio would give them.
final class CardBuffers: @unchecked Sendable {
    let list: UnsafeMutableAudioBufferListPointer
    let channels: Int
    let frames: Int
    private let isInterleaved: Bool
    private let memory: UnsafeMutablePointer<Float>

    init(channels: Int, frames: Int, isInterleaved: Bool = true) {
        (self.channels, self.frames, self.isInterleaved) = (channels, frames, isInterleaved)
        memory = .allocate(capacity: channels * frames)
        memory.initialize(repeating: 0, count: channels * frames)
        list = AudioBufferList.allocate(maximumBuffers: isInterleaved ? 1 : channels)
        let size = MemoryLayout<Float>.size * frames
        for i in 0..<list.count {
            let inside = isInterleaved ? channels : 1
            list[i] = AudioBuffer(
                mNumberChannels: UInt32(inside), mDataByteSize: UInt32(size * inside),
                mData: memory + i * frames)
        }
    }

    deinit {
        free(list.unsafeMutablePointer)
        memory.deallocate()
    }

    func silence() { memory.update(repeating: 0, count: channels * frames) }

    func sample(_ frame: Int, _ channel: Int) -> Float {
        memory[isInterleaved ? frame * channels + channel : channel * frames + frame]
    }
}

/// Sound cards that do not exist, to follow their speed or to listen with. **Tests never use the real ones:**
/// another test looks into the source to make sure.
///
/// Each of them runs on a thread of its own, in real time, and its times lie as far beside the truth as those
/// of a real card that was measured once.
final class PretendedDevices: OutputDevices {
    struct Card: Sendable {
        var name = "Card"
        var rate = 44_100.0
        var millionths = -9.3
        var frames = 512
        var channels = 2
        var isThere = true
        /// It says that it runs, but nothing comes.
        var isStuck = false
        /// Then it does not open.
        var error: Int32 = 0
        /// Opening and closing take so long.
        var hangsFor = 0.0
        /// Asking for its rate takes so long.
        var rateTakes = 0.0
    }

    private let cards: Mutex<[String: Card]>
    private let opened = Atomic(0)
    private let closed = Atomic(0)
    /// What the first two channels have played, one frame after the other, and when.
    private let played = Mutex<[(left: Float, right: Float, time: Int64)]>([])

    init(_ cards: [String: Card]) { self.cards = Mutex(cards) }

    func change(_ uid: String, _ change: (inout Card) -> Void) { cards.withLock { change(&$0[uid]!) } }
    /// How many are in use right now, and how often one was opened.
    var inUse: Int { opened.load(ordering: .relaxed) - closed.load(ordering: .relaxed) }
    var openCount: Int { opened.load(ordering: .relaxed) }
    func forget() { played.withLock { $0 = [] } }
    var sound: [(left: Float, right: Float, time: Int64)] { played.withLock { $0.map(\.self) } }

    func all(for _: OutputPurpose) -> [AudioDeviceClock.Device] {
        cards.withLock { cards in
            cards.filter(\.value.isThere).map { AudioDeviceClock.Device(uid: $0.key, name: $0.value.name) }
        }
    }

    func open(
        _ uid: String, for _: OutputPurpose, _ make: (Double) -> (any OutputBlocks)?
    ) throws(OutputFailure) -> any OpenOutput {
        guard let card = cards.withLock({ $0[uid] }), card.isThere else { throw .missing }
        if card.hangsFor > 0 { Thread.sleep(forTimeInterval: card.hangsFor) }
        guard card.error == 0, let blocks = make(card.rate) else { throw OutputFailure(number: card.error) }
        opened.add(1, ordering: .relaxed)
        let running = Running(self, uid)
        let thread = Thread { running.play(blocks) }
        thread.qualityOfService = .userInteractive
        thread.start()
        return running
    }

    private final class Running: OpenOutput, Sendable {
        private let devices: PretendedDevices
        private let uid: String
        private let isClosing = Atomic(false)

        init(_ devices: PretendedDevices, _ uid: String) { (self.devices, self.uid) = (devices, uid) }

        private var card: Card? { devices.cards.withLock { $0[uid] }.flatMap { $0.isThere ? $0 : nil } }
        var rate: Double? {
            if let pause = card?.rateTakes, pause > 0 { Thread.sleep(forTimeInterval: pause) }
            return card?.rate
        }

        func close() {
            guard !isClosing.exchange(true, ordering: .relaxed) else { return }
            if let pause = card?.hangsFor, pause > 0 { Thread.sleep(forTimeInterval: pause) }
            devices.closed.add(1, ordering: .relaxed)
        }

        func play(_ blocks: any OutputBlocks) {
            var random = SeededRandom(5)
            var (frame, time, rate) = (0.0, Double(HostClock.now), 0.0)
            var buffers: CardBuffers?
            while !isClosing.load(ordering: .relaxed), let card {
                // With another rate a real card is silent for a moment, and then counts from anywhere.
                if card.rate != rate || buffers == nil {
                    usleep(rate == 0 ? 0 : 200_000)
                    (frame, time, rate) = (0, Double(HostClock.now), card.rate)
                    buffers = CardBuffers(channels: card.channels, frames: card.frames)
                }
                guard let buffers else { return }
                let length = 1e9 / (rate * (1 + card.millionths / 1e6))
                frame += Double(card.frames)
                time += Double(card.frames) * length
                mach_wait_until(HostClock.ticks(at: Int64(time)))
                guard !card.isStuck else { continue }
                let beside = Double.random(in: -12_000...12_000, using: &random)
                // It plays the block a little after it has asked for it.
                let heard = time + Double(card.frames) * length
                var stamp = AudioTimeStamp()
                stamp.mSampleTime = frame
                stamp.mHostTime = HostClock.ticks(at: Int64(heard + beside))
                stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
                buffers.silence()
                blocks.play(buffers.list, at: stamp)
                devices.played.withLock { played in
                    guard played.count < 2_000_000 else { return }
                    for i in 0..<buffers.frames {
                        played.append((
                            buffers.sample(i, 0), buffers.sample(i, min(1, buffers.channels - 1)),
                            Int64(heard + Double(i) * length)))
                    }
                }
            }
        }
    }
}
