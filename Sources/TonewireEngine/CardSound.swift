// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Synchronization
import TonewireAudio
import TonewireNet

/// Brings one block of Core Audio to a `CardToNetwork`.
///
/// **Runs on the real-time thread of the audio system.** So it takes no lock, waits for nothing and allocates
/// no memory.
final class CardSound: Sendable {
    private let toNetwork: CardToNetwork
    /// Blocks that were as expected.
    private let blocks: Blocks

    /// It counts on, no matter how often the card is opened.
    final class Blocks: Sendable {
        private let count = Atomic(0)
        var value: Int { count.load(ordering: .relaxed) }
        func add() { count.add(1, ordering: .relaxed) }
    }

    init(into toNetwork: CardToNetwork, counting blocks: Blocks) {
        self.toNetwork = toNetwork
        self.blocks = blocks
    }

    /// If the card suddenly has other channels, the block is left out. Otherwise a sound could end up in the
    /// place of another one. Then the sender fades out, and the engine opens the card anew.
    func take(_ list: UnsafePointer<AudioBufferList>, _ time: UnsafePointer<AudioTimeStamp>) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        var channels = 0
        var frames = Int.max
        for i in 0..<buffers.count {
            let count = Int(buffers[i].mNumberChannels)
            guard count > 0, buffers[i].mData != nil else { continue }
            channels += count
            frames = min(frames, Int(buffers[i].mDataByteSize) / (count * MemoryLayout<Float>.size))
        }
        guard channels == toNetwork.channels, frames > 0 else { return }
        let hasTime = time.pointee.mFlags.contains(.hostTimeValid)
        toNetwork.take(frames: frames, at: hasTime ? HostClock.time(ofTicks: time.pointee.mHostTime) : 0) {
            channel in
            Self.samples(of: channel, in: buffers)
        }
        blocks.add()
    }

    /// Some cards give all channels in one buffer, others each of them in its own.
    private static func samples(
        of channel: Int, in buffers: UnsafeMutableAudioBufferListPointer
    ) -> (samples: UnsafePointer<Float>, stride: Int)? {
        var first = 0
        for i in 0..<buffers.count {
            let count = Int(buffers[i].mNumberChannels)
            guard count > 0, let data = buffers[i].mData else { continue }
            if channel < first + count {
                return (UnsafePointer(data.assumingMemoryBound(to: Float.self) + channel - first), count)
            }
            first += count
        }
        return nil
    }
}
