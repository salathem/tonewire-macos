// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// The header of an RTP packet, checked far enough that the audio inside may be read.
public struct RTPPacket: Equatable, Sendable {
    /// Which format it claims to be. Some talkers send another number than they announced
    /// (SPEC section 2), so on its own this only tells one stream from another.
    public let payloadType: UInt8
    public let sequenceNumber: UInt16
    /// Number of the first frame.
    public let timestamp: UInt32
    /// Who sends.
    public let ssrc: UInt32
    /// Where the audio lies in the packet. Never empty.
    public let audio: Range<Int>

    /// `nil`: not such a packet, or a broken one.
    public init?(_ raw: UnsafeRawBufferPointer) {
        guard raw.count >= 12, raw[0] >> 6 == 2 else { return nil }
        let payloadType = raw[1] & 0x7F
        // Numbers below 96 are fixed formats, never L24 at 48 kHz (SPEC section 2).
        guard payloadType >= 96 else { return nil }
        // Further sources may come first, then an extension. Neither matters here,
        // but both move the start of the audio.
        var start = 12 + 4 * Int(raw[0] & 0x0F)
        var end = raw.count
        if raw[0] & 0x10 != 0 {
            guard start + 4 <= end else { return nil }
            start += 4 + 4 * (Int(raw[start + 2]) << 8 | Int(raw[start + 3]))
        }
        if raw[0] & 0x20 != 0 {
            // The last byte says how many bytes at the end are padding, itself included.
            guard raw[end - 1] > 0 else { return nil }
            end -= Int(raw[end - 1])
        }
        guard start < end else { return nil }
        self.payloadType = payloadType
        sequenceNumber = UInt16(raw[2]) << 8 | UInt16(raw[3])
        timestamp = Self.number(raw, 4)
        ssrc = Self.number(raw, 8)
        audio = start..<end
    }

    private static func number(_ raw: UnsafeRawBufferPointer, _ start: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 << 8 | UInt32(raw[start + $1]) }
    }
}
