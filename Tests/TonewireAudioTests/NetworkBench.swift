// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireNet

/// Talkers, the network, a `Receiver`, a `NetworkToCard` and a card that plays, in artificial time.
final class NetworkBench {
    let network: ReceiverBench
    let card: NetworkToCard
    /// How many frames the card asks for at once.
    let frames: Int
    private let ppm: Double
    /// By channel of the card.
    private(set) var heard: [[Float]]
    /// The delay after every block, if something was playing.
    private(set) var delays: [Double] = []
    private var block = 0
    /// So many blocks before they are heard the card asks for them.
    var ahead = 0

    /// - Parameters:
    ///   - connect: the channel of the network for every channel of the card, as slot · 8 + channel.
    ///   - ppm: how much faster the clock of the card is.
    init(
        _ talkers: [Int: TestTalker], connect: [Int?] = [0], rate: Double = 48_000, frames: Int = 64, ppm: Double = 0
    ) {
        network = ReceiverBench(talkers)
        card = NetworkToCard(rate: rate, channels: max(1, connect.count))!
        self.frames = frames
        self.ppm = ppm
        heard = Array(repeating: [], count: connect.count)
        for (channel, source) in connect.enumerated() {
            card.connect(source.flatMap { NetworkChannel($0) }, to: channel)
        }
        network.onBlock = { [card, unowned network] block in
            card.take(SoundBlock(block, of: network.receiver), now: network.now)
        }
    }

    var status: BufferStatus { card.bridge.status(at: network.now) }
    /// In milliseconds. 0: nothing is playing.
    var delay: Double { Double(status.delay ?? 0) / 1e6 }

    /// Forgets what was heard so far.
    func forget() {
        for channel in heard.indices { heard[channel] = [] }
        delays = []
        network.forget()
    }

    func run(_ seconds: Double) {
        let length = Double(frames) / (card.rate * (1 + ppm / 1e6))
        let end = network.second + seconds
        while network.second < end - length / 2 {
            block += 1
            let time = Double(block) * length
            network.run(time - network.second)
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            defer { samples.deallocate() }
            let begin = network.beginning + Int64((time + Double(ahead - 1) * length) * 1e9)
            card.render(frames: frames, at: begin, now: network.now) { channel in
                // The one before has just been filled.
                if channel > 0, channel <= heard.count { keep(samples, channel - 1) }
                return (samples, 1)
            }
            if let last = heard.indices.last { keep(samples, last) }
            if status.isPlaying { delays.append(delay) }
        }
    }

    private func keep(_ samples: UnsafeMutablePointer<Float>, _ channel: Int) {
        heard[channel] += UnsafeBufferPointer(start: samples, count: frames)
    }

    /// Forgets what was before, and says when nothing at all was heard, in seconds of the network.
    func gaps(in seconds: Double, channel: Int = 0) -> [ClosedRange<Double>] {
        let begin = network.second
        forget()
        run(seconds)
        let length = Double(frames) / card.rate
        var (gaps, since): ([ClosedRange<Double>], Int?) = ([], nil)
        let sound = heard[channel]
        for block in 0...sound.count / frames {
            let isInside = block < sound.count / frames
            if isInside, sound[block * frames..<(block + 1) * frames].allSatisfy({ $0 == 0 }) {
                since = since ?? block
            } else if let first = since {
                gaps.append(begin + Double(first) * length...begin + Double(block) * length)
                since = nil
            }
        }
        return gaps
    }
}

extension BlockSource {
    /// Asks for one block like a sender. `false`: it had nothing.
    func fill(_ samples: inout [Float], channels: Int = 1, at time: Int64) -> Bool {
        samples.withUnsafeMutableBufferPointer {
            fill(OutgoingBlock(time: time, channels: channels, samples: $0.baseAddress!))
        }
    }
}

extension CardToNetwork {
    /// The same in artificial time.
    func fill(_ samples: inout [Float], channels: Int = 1, slot: Int = 0, at time: Int64, now: Int64) -> Bool {
        samples.withUnsafeMutableBufferPointer {
            fill(OutgoingBlock(time: time, channels: channels, samples: $0.baseAddress!), slot, now: now)
        }
    }
}
