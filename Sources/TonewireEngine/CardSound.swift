// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Synchronization
import TonewireAudio
import TonewireNet

/// The buffers of one block of Core Audio. Some cards give all channels in one buffer, others each of them in
/// its own.
///
/// **It is used on the real-time thread of the audio system.** So it takes no lock, waits for nothing and
/// allocates no memory.
private struct CardBlock {
    let buffers: UnsafeMutableAudioBufferListPointer
    let channels: Int
    let frames: Int

    init(_ list: UnsafeMutablePointer<AudioBufferList>) {
        buffers = UnsafeMutableAudioBufferListPointer(list)
        var (channels, frames) = (0, Int.max)
        for i in 0..<buffers.count {
            let count = Int(buffers[i].mNumberChannels)
            guard count > 0, buffers[i].mData != nil else { continue }
            channels += count
            frames = min(frames, Int(buffers[i].mDataByteSize) / (count * MemoryLayout<Float>.size))
        }
        self.channels = channels
        self.frames = channels > 0 ? frames : 0
    }

    func samples(of channel: Int) -> (samples: UnsafeMutablePointer<Float>, stride: Int)? {
        var first = 0
        for i in 0..<buffers.count {
            let count = Int(buffers[i].mNumberChannels)
            guard count > 0, let data = buffers[i].mData else { continue }
            if channel < first + count {
                return (data.assumingMemoryBound(to: Float.self) + channel - first, count)
            }
            first += count
        }
        return nil
    }

    func silence() {
        for i in 0..<buffers.count {
            guard let data = buffers[i].mData else { continue }
            memset(data, 0, Int(buffers[i].mDataByteSize))
        }
    }

    /// The first time in a program, Swift needs a little memory for this type. So whoever uses it on a
    /// real-time thread does it once before with an empty block.
    static func withNothing(
        _ use: (UnsafeMutablePointer<AudioBufferList>, UnsafePointer<AudioTimeStamp>) -> Void
    ) {
        var (list, time) = (AudioBufferList(), AudioTimeStamp())
        use(&list, &time)
    }

    static func time(_ stamp: UnsafePointer<AudioTimeStamp>) -> Int64 {
        stamp.pointee.mFlags.contains(.hostTimeValid) ? HostClock.time(ofTicks: stamp.pointee.mHostTime) : 0
    }
}

/// Counts blocks that were as expected. It counts on, no matter how often the card is opened.
final class BlockCounter: Sendable {
    private let count = Atomic(0)
    var value: Int { count.load(ordering: .relaxed) }
    func add() { count.add(1, ordering: .relaxed) }
}

/// Brings the blocks of Core Audio to a `CardToNetwork`, on the real-time thread of the audio system.
final class CardSound: Sendable {
    private let toNetwork: CardToNetwork
    private let blocks: BlockCounter

    init(into toNetwork: CardToNetwork, counting blocks: BlockCounter) {
        self.toNetwork = toNetwork
        self.blocks = blocks
        CardBlock.withNothing { take($0, $1) }
    }

    /// If the card suddenly has other channels, the block is left out. Otherwise a sound could end up in the
    /// place of another one. Then the sender fades out, and the engine opens the card anew.
    func take(_ list: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        let block = CardBlock(UnsafeMutablePointer(mutating: list))
        guard block.channels == toNetwork.channels, block.frames > 0 else { return }
        toNetwork.take(frames: block.frames, at: CardBlock.time(time)) { channel in
            block.samples(of: channel).map { (UnsafePointer($0.samples), $0.stride) }
        }
        blocks.add()
    }
}

/// Fills the blocks of Core Audio from the `StreamInputs`, on the real-time thread of the audio system.
final class NetworkSound: Sendable {
    private let fromNetwork: StreamInputs
    private let blocks: BlockCounter

    init(from fromNetwork: StreamInputs, counting blocks: BlockCounter) {
        self.fromNetwork = fromNetwork
        self.blocks = blocks
        CardBlock.withNothing { fill($0, $1) }
    }

    /// If the card suddenly has other channels, all of it is silent, for the same reason. Whatever was in the
    /// buffers before is never heard.
    func fill(_ list: UnsafeMutablePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        let block = CardBlock(list)
        guard block.channels == fromNetwork.channels, block.frames > 0,
            block.frames <= NetworkToCard.frameLimit
        else { return block.silence() }
        fromNetwork.render(frames: block.frames, at: CardBlock.time(time)) { block.samples(of: $0) }
        blocks.add()
    }
}
