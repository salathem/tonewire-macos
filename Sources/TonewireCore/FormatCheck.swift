// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Looks into the packets of one stream: is it really the format somebody told us? Until that is clear,
/// nobody hears it, because the wrong format is noise at full level (SPEC section 2).
///
/// L24 can be mistaken for L16 only if both have packets of the same length, so with 2, 4, 6 or 8
/// channels against 3, 6, 9 or 12.
///
/// **It should be L24:** `FormatProbe` stops it as soon as it is certainly L16. If that stays unclear for
/// a second, we believe the talker.
///
/// **It should be L16:** the other way round. Here nobody is believed. The first of every three channels
/// is the same in both ways, so it is always safe. The other two would be noise if it were L24. They
/// stay silent until the packets themselves prove that it is L16. As soon as it is certainly L24 instead,
/// it stops.
///
/// Allocates no memory.
struct FormatCheck {
    /// Two bytes per sample instead of three.
    let isL16: Bool
    private var asL24 = FormatProbe()
    private var asL16 = L16Probe()
    /// L16 with this number of channels cannot be L24.
    private var isUnmistakable = false

    init(_ format: SampleFormat) { isL16 = format == .l16 }

    var bytesPerSample: Int { isL16 ? 2 : 3 }

    /// All channels may be heard.
    var isCleared: Bool { isL16 ? isUnmistakable || asL16.isProven : asL24.isCleared }
    /// Some channels may be heard and others not. This one may.
    var isFirstCleared: Bool { isL16 && asL16.isFirstCleared }
    /// It is loud just now, and nobody knows yet what it is. That is no moment to begin.
    var isInDoubt: Bool { isL16 && !isUnmistakable && asL16.isInDoubt }

    /// `false`: it is another format, or we do not understand it. Nobody may hear this packet.
    ///
    /// `audio` holds this many frames with this many channels.
    mutating func take(
        _ raw: UnsafeRawBufferPointer, _ audio: Range<Int>, frames: Int, channels: Int
    ) -> Bool {
        guard isL16 else { return asL24.take(raw, audio, frames: frames, channels: channels) }
        guard channels % 3 == 0, channels <= L16Probe.channelLimit else {
            isUnmistakable = true
            return true
        }
        return asL16.take(raw, audio, frames: frames, channels: channels)
    }
}
