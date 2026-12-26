// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import TonewireCore

// MARK: Sound

/// The sound of a channel at a frame, as a whole number with 24 bits.
package typealias Sound = @Sendable (_ channel: Int, _ frame: Int64) -> Int32

/// Every channel is 40 Hz higher than the one before it.
package func sine(from hertz: Double = 440, level: Double = 0.5) -> Sound {
    { channel, frame in
        let angle = 2 * .pi * (hertz + 40 * Double(channel)) * Double(frame) / 48_000
        return Int32((level * 8_388_607 * sin(angle)).rounded())
    }
}

/// Another number for every frame and channel, never zero. So every frame in the wrong place shows.
/// Two streams that lie on each other have the same frame at the same time, but not the same number.
package func numbers(_ stream: Int = 0) -> Sound {
    { channel, frame in Int32((frame &* 16 &+ Int64(channel)) & 0x3F_FFFF) + 1 + Int32(stream) << 22 }
}

/// The frame a value of `numbers` stands for, or -1. It starts again after 2¹⁸ frames.
package func frame(in value: Float, channel: Int, stream: Int = 0) -> Int64 {
    let number = Int64((value * 8_388_608).rounded()) - 1 - Int64(stream) << 22
    return number >= 0 && number & 15 == Int64(channel) ? number >> 4 : -1
}

/// The same for 16 bits. It starts again after 2¹² frames.
package let numbers16: Sound = { channel, frame in Int32((frame &* 8 &+ Int64(channel)) & 0x7FFF) << 8 }

package func frame16(in value: Float, channel: Int) -> Int64 {
    let number = Int64((value * 32_768).rounded())
    return number >= 0 && number & 7 == Int64(channel) ? number >> 3 : -1
}

/// Every frame is the next one after the one before it.
package func isUnbroken(_ frames: [Int64], startsAgainAfter round: Int64 = 1 << 18) -> Bool {
    !frames.contains(-1) && zip(frames, frames.dropFirst()).allSatisfy { $1 == ($0 + 1) % round }
}

package func largestStep(_ sound: some Collection<Float>) -> Float {
    zip(sound, sound.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

/// How large it may be in a sine that fades out within 1 ms.
package func allowedStep(_ hertz: Double, level: Double) -> Float {
    Float(level * (2 * sin(.pi * hertz / 48_000) + 1.5 / 47.9) * 1.005)
}

/// How large it is in a sine that goes on undisturbed.
package func undisturbedStep(_ hertz: Double, level: Double) -> Float {
    Float(level * 2 * sin(.pi * hertz / 48_000) * 1.001)
}

// MARK: - A talker

/// What a user would enter by hand.
package func l24(_ channels: Int) -> ExpectedStream { ExpectedStream(format: .l24, channels: channels)! }
package func l16(_ channels: Int) -> ExpectedStream { ExpectedStream(format: .l16, channels: channels)! }

/// What a talker sends. In artificial time with a `ReceiverBench`, in real time over the loopback interface.
package struct TestTalker: Sendable {
    package var channels: Int
    /// Per packet.
    package var frames: Int
    package var rate: Double
    package var payloadType: UInt8
    /// Its address.
    package var source = address("192.0.2.1")
    package var ssrc: UInt32
    package var sequenceNumber: UInt16
    /// The timestamp of frame 0.
    package var firstTimestamp: UInt32
    /// Its clock is faster by this many millionths.
    package var ppm: Double
    package var sound: Sound
    /// How many milliseconds after its last frame a packet arrives. `nil`: never.
    package var delay: @Sendable (_ packet: Int, _ second: Double) -> Double? = { _, _ in 0.2 }
    package var isOn = true
    /// 24 or 16. With 16 only the upper two bytes go out.
    package var bits: Int

    /// The next frame and packet.
    package var frame: Int64 = 0
    package var packet = 0

    package init(
        channels: Int = 8, frames: Int = 48, rate: Double = 48_000, payloadType: UInt8 = 99,
        ssrc: UInt32 = 0x1234_5678, sequenceNumber: UInt16 = 0, firstTimestamp: UInt32 = 0, ppm: Double = 0,
        sound: @escaping Sound = sine(), bits: Int = 24
    ) {
        self.channels = channels
        self.frames = frames
        self.rate = rate
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.sequenceNumber = sequenceNumber
        self.firstTimestamp = firstTimestamp
        self.ppm = ppm
        self.sound = sound
        self.bits = bits
    }

    /// What this talker really sends.
    package var stream: ExpectedStream { bits == 16 ? l16(channels) : l24(channels) }

    /// When the frame was recorded, in nanoseconds.
    package func time(of frame: Int64) -> Int64 { Int64(Double(frame) / (rate * (1 + ppm / 1e6)) * 1e9) }

    package func bytes(_ first: Int64, _ sequenceNumber: UInt16) -> [UInt8] {
        let timestamp = firstTimestamp &+ UInt32(truncatingIfNeeded: first)
        return [UInt8](unsafeUninitializedCapacity: 12 + bits / 8 * frames * channels) { bytes, count in
            (bytes[0], bytes[1]) = (0x80, payloadType)
            (bytes[2], bytes[3]) = (UInt8(sequenceNumber >> 8), UInt8(sequenceNumber & 0xFF))
            for i in 0..<4 {
                bytes[4 + i] = UInt8(truncatingIfNeeded: timestamp >> UInt32(24 - 8 * i))
                bytes[8 + i] = UInt8(truncatingIfNeeded: ssrc >> UInt32(24 - 8 * i))
            }
            count = 12
            for i in 0..<Int64(frames) {
                for channel in 0..<channels {
                    let value = sound(channel, first + i)
                    bytes[count] = UInt8(truncatingIfNeeded: value >> 16)
                    bytes[count + 1] = UInt8(truncatingIfNeeded: value >> 8)
                    if bits == 24 { bytes[count + 2] = UInt8(truncatingIfNeeded: value) }
                    count += bits / 8
                }
            }
        }
    }

    package func with(_ change: (inout TestTalker) -> Void) -> TestTalker {
        var new = self
        change(&new)
        return new
    }
}
