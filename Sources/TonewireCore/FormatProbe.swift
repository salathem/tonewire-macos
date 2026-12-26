// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Is it really L24? L16 with 3, 6, 9 or 12 channels has packets just as long as L24 with 2, 4, 6
/// or 8. Read as L24 it is noise at almost full level, however quiet it is (SPEC section 2).
///
/// **The same bytes, read in two ways.** Sound changes little from frame to frame, read wrongly it
/// jumps. So the squares of the steps are added up for both ways. The level does not matter: even
/// loud noise in L24 jumps at least as much when it is read as L16.
///
/// **Never take L24 for L16.** Clipped sound and square waves also jump when read correctly, but
/// always between the same values. So only steps between values count that this block has not had yet,
/// and it takes many of them. One case remains: exactly 8 bits in an even channel, while the channel
/// before it is silent except for the last bit. That looks the same in both ways.
///
/// **Quiet L16.** In one millisecond a quiet sound only passes through a few values, which is not
/// enough evidence. But then the high byte of the second value is nothing but the sign of the low one,
/// in every single frame, and the low one moves. In L24 these would be one channel and the next. And the
/// third value is sound in L16, but in L24 it is the lower 16 bits of the second one, and those look
/// like dice. The first value does not count here: it is the same in both ways, and a loud one would
/// hide everything. One block can look like this by accident, many in one second cannot. Tried with
/// random sound: no false alarm in 9000 runs, and less than 0.5 % missed if the third channel is loud
/// noise.
///
/// Allocates no memory.
struct FormatProbe {
    /// It decides nothing before that.
    private static let minimumFrames = 48
    private static let minimumEvidence = 20
    /// It must be this much calmer as L16.
    private static let muchCalmer = 8
    /// In L24 every second channel must be this much calmer than the dice below it, before it may
    /// play at once.
    private static let safelyCalm = 4
    /// From here on it looks like dice: an eighth of what pure chance gives in 16 bits on average,
    /// 2⁴⁸ / 6.
    private static let diceFrom = (1 << 48) / 48
    /// One second. If it stays unclear for that long, we believe the talker.
    private static let unclearLimit = 48_000
    /// This many blocks within one second, and it is quiet L16.
    private static let quietLimit = 20
    /// It passes through this many values then. A clipped sound or a square wave only knows top and
    /// bottom.
    private static let quietValues = 5

    /// It may be heard. Before that it was silent, or it was not clear yet what it is.
    private(set) var isCleared = false
    private var unclearFrames = 0
    /// Since the first sound that is certainly not quiet L16. From then on silence counts too,
    /// otherwise many beats of a click with pauses would be missing.
    private var hasStarted = false
    /// For every two channels: how many blocks of this second looked like quiet L16, and how many
    /// like the dice in L24.
    private var quiet = InlineArray<4, Int>(repeating: 0)
    private var dice = InlineArray<4, Int>(repeating: 0)
    private var framesOfSecond = 0

    // The current block
    private var frames = 0
    private var all24 = 0
    private var all16 = 0
    private var new24 = 0
    private var new16 = 0
    private var evidence = 0
    private var changes = false
    private var pairs = InlineArray<4, Pair>(repeating: Pair())
    /// The values that `high` has already had.
    private var seen = ByteSet()

    /// Two channels in L24, or three in L16, over one block.
    private struct Pair {
        var hasSound = false
        /// In every frame.
        var isOnlySign = true
        var changes = false
        /// The second value in L24 was zero in every frame.
        var secondIsSilent = true
        var last: UInt8?
        /// Of `high`.
        var values = ByteSet()
        /// Squares of the steps: the second value in L24, and the third in L16.
        var second24 = 0
        var third16 = 0
        var steps = 0

        mutating func take(_ now: SixBytes) {
            if !now.isZero { hasSound = true }
            if !now.isOnlySign { isOnlySign = false }
            if now.b24 != 0 { secondIsSilent = false }
            if let last, last != now.low { changes = true }
            last = now.low
            _ = values.insert(now.high)
        }
    }

    /// Two values in L24 or three in L16, all on the scale of 24 bits.
    private struct SixBytes {
        let a24, b24, a16, b16, c16: Int
        /// The highest byte of the second value in L24. In L16 it is the lowest one of the second
        /// value, and that is almost always chance.
        let high: UInt8
        /// The lowest byte of the first value in L24.
        let low: UInt8

        init(_ raw: UnsafeRawBufferPointer, _ start: Int) {
            let first = raw.word(at: start)
            high = raw[start + 3]
            low = raw[start + 2]
            a24 = first << 8 | Int(raw[start + 2])
            b24 = raw.word(at: start + 3) << 8 | Int(raw[start + 5])
            a16 = first << 8
            b16 = raw.word(at: start + 2) << 8
            c16 = raw.word(at: start + 4) << 8
        }

        var isZero: Bool { a24 == 0 && b24 == 0 }
        var isOnlySign: Bool { FormatProbe.isOnlySign(low, of: high) }
    }

    /// Read as L16, the value of these two bytes lies between -127 and 126. The two ends do not count:
    /// a clipped sound in L24 would be there too.
    static func isOnlySign(_ byte: UInt8, of next: UInt8) -> Bool {
        byte == (next >= 128 ? 0xFF : 0) && next != 0x7F && next != 0x80
    }

    /// `false`: it is L16. Nobody may hear this packet.
    ///
    /// `audio` holds this many frames with this many channels, three bytes each.
    mutating func take(
        _ raw: UnsafeRawBufferPointer, _ audio: Range<Int>, frames: Int, channels: Int
    ) -> Bool {
        // One and a half times as many channels only exist for an even number.
        // And we never play more than eight.
        guard channels % 2 == 0, channels <= ReceivedStream.channelLimit else {
            isCleared = true
            return true
        }
        for number in 0..<channels / 2 { compare(raw, audio, pair: number, frames: frames, channels: channels) }
        self.frames += frames
        guard self.frames >= Self.minimumFrames else { return true }
        defer { startBlock() }
        // If the lowest byte stands still, it is material with 16 or 8 bits, filled up with zeros.
        if changes, evidence >= Self.minimumEvidence, all16 < all24 / Self.muchCalmer,
           new16 < new24 / Self.muchCalmer {
            return false
        }
        var hasSound = false
        var isSuspicious = false
        var isCalm = true
        for number in 0..<channels / 2 {
            let pair = pairs[number]
            let isDice = pair.steps > 0 && pair.third16 >= pair.steps * Self.diceFrom
            if isDice {
                dice[number] += 1
            } else if pair.isOnlySign, pair.changes, pair.values.count >= Self.quietValues {
                isSuspicious = true
                quiet[number] += 1
            }
            if quiet[number] >= Self.quietLimit, quiet[number] > dice[number] { return false }
            // If it were L16, only every second channel would be noise. If that one is calm and there
            // are dice below it, it is not L16. If it stands still for just one block, that says
            // nothing: a quiet hum in L16 does so too.
            if !pair.secondIsSilent, !isDice || pair.second24 > pair.third16 / Self.safelyCalm {
                isCalm = false
            }
            if pair.hasSound {
                hasSound = true
                if !pair.isOnlySign { hasStarted = true }
            }
        }
        framesOfSecond += self.frames
        if framesOfSecond >= Self.unclearLimit {
            framesOfSecond = 0
            quiet = InlineArray(repeating: 0)
            dice = InlineArray(repeating: 0)
        }
        if !isCleared {
            if hasSound ? !isSuspicious : hasStarted { unclearFrames += self.frames }
            isCleared = hasSound && isCalm || unclearFrames >= Self.unclearLimit
        }
        return true
    }

    /// Goes through one pair of channels in one packet.
    private mutating func compare(
        _ raw: UnsafeRawBufferPointer, _ audio: Range<Int>, pair number: Int, frames: Int, channels: Int
    ) {
        var start = audio.lowerBound + 6 * number
        var pair = pairs[number]
        var before = SixBytes(raw, start)
        var wasNew = seen.insert(before.high)
        pair.take(before)
        for _ in 1..<frames {
            start += 3 * channels
            let now = SixBytes(raw, start)
            let nowNew = seen.insert(now.high)
            let (a, b) = (now.a24 - before.a24, now.b24 - before.b24)
            let (c, d, e) = (now.a16 - before.a16, now.b16 - before.b16, now.c16 - before.c16)
            // At most 2⁵⁰ per step, and 9000 bytes hold fewer than 2¹¹ steps: this never overflows.
            let as24 = a * a + b * b
            let as16 = c * c + d * d + e * e
            all24 += as24
            all16 += as16
            if nowNew, wasNew {
                new24 += as24
                new16 += as16
                evidence += 1
            }
            pair.second24 += b * b
            pair.third16 += e * e
            pair.steps += 1
            if now.low != before.low { changes = true }
            pair.take(now)
            before = now
            wasNew = nowNew
        }
        pairs[number] = pair
    }

    private mutating func startBlock() {
        (frames, all24, all16, new24, new16, evidence, changes) = (0, 0, 0, 0, 0, 0, false)
        seen = ByteSet()
        pairs = InlineArray(repeating: Pair())
    }
}

/// Which values of a byte have come so far.
struct ByteSet {
    private var bits = InlineArray<4, UInt64>(repeating: 0)

    /// `true`: this one is new.
    mutating func insert(_ byte: UInt8) -> Bool {
        let place = Int(byte >> 6)
        let bit: UInt64 = 1 << UInt64(byte & 63)
        guard bits[place] & bit == 0 else { return false }
        bits[place] |= bit
        return true
    }

    var count: Int {
        bits[0].nonzeroBitCount + bits[1].nonzeroBitCount + bits[2].nonzeroBitCount + bits[3].nonzeroBitCount
    }
}

extension UnsafeRawBufferPointer {
    /// The signed number of 16 bits that starts here.
    func word(at start: Int) -> Int {
        Int(Int16(bitPattern: UInt16(self[start]) << 8 | UInt16(self[start + 1])))
    }
}
