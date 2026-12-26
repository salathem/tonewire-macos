// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Is it really L16? The counterpart of `FormatProbe`, for three, six, nine or twelve channels.
///
/// **The same bytes.** Six of them are three channels in L16 or two in L24. The first value is the same in
/// both ways. If it is really L24, then the second value in L16 starts with the lowest byte of the first
/// channel, and the third value is the lower 16 bits of the second channel. Both look like dice.
///
/// **Proof that it is L16.** Read as L24, the second channel begins with the lower byte of the second value.
/// So it jumps wildly whenever that value moves. If the second value is silent, only the third one is
/// left. Then the second channel in L24 jumps by 65 536 whenever the sound changes its sign. Read as L16, all
/// of this is calm. One clear block is enough, or many that are less clear.
///
/// **Proof that it is L24.** One of the values looks like dice, but read as L24 it is calm sound. Clipped
/// sound and square waves in L16 also jump, but always between the same values, so those do not count.
///
/// Tried with 160 000 random mixtures of artificial sound in L24: none was taken for L16. Real L16 is usually
/// recognised within 20 ms. If the second or third channel begins with loud white noise, a square wave or a
/// loud sine above 4 kHz, it may stay silent.
///
/// Allocates no memory.
struct L16Probe {
    static let channelLimit = 12
    /// It decides nothing before that.
    private static let blockFrames = 48
    /// An eighth of what pure chance gives in 16 bits on average, 2³² / 6. From here on it looks like dice.
    private static let diceFrom = (1 << 32) / 48
    private static let muchCalmer = 8
    private static let minimumEvidence = 20
    /// If less is clear, it takes this many blocks within one second, and as many as there are with dice.
    private static let provenFrom = 20
    /// A sound passes through at least so many values in one block. If the third value passes through fewer, L16
    /// must be calmer by far.
    private static let soundValues = 5
    private static let calmer = 4
    private static let vastlyCalmer = 1024
    /// Below this it is only the noise of an open input: 54 dB below full level.
    private static let loudFrom = 64
    /// One second.
    private static let second = 48_000

    private(set) var isProven = false
    /// The other channels were completely silent so far, so nothing speaks against the first one.
    private(set) var isFirstCleared = false
    private var onlyFirst = true
    private(set) var isInDoubt = false
    /// So long it was loud without proof.
    private var doubtfulFrames = 0
    /// Per three channels: how many blocks of this second look like L16.
    private var likeL16 = InlineArray<4, Int>(repeating: 0)
    private var blocksWithDice = 0
    private var framesOfSecond = 0

    // The current block
    private var frames = 0
    private var triples = InlineArray<4, Triple>(repeating: Triple())

    /// Three channels in L16, or two in L24, over one block.
    private struct Triple {
        private struct Frame {
            let second16, third16, second24: Int
            /// The bytes 2, 3 and 4 have values this block has not had yet.
            let isNew: (Bool, Bool, Bool)
        }

        private var last: Frame?
        /// Squares of the steps, each on its own scale.
        private var second16 = 0
        private var third16 = 0
        private var second24 = 0
        private var steps = 0
        /// Steps between two new values of these bytes.
        private var evidence = (byte2: 0, byte3: 0, byte4: 0)
        private var seen = (byte2: ByteSet(), byte3: ByteSet(), byte4: ByteSet(), byte5: ByteSet())
        /// The second value in L16 lies between -127 and 126, in every frame.
        private var secondIsQuiet = true
        /// If it is L24: the lowest byte of the first channel is always zero, so there are only 16 bits.
        private var isWithoutDust = true
        /// If it is L24: the second channel is negative at times.
        private var hasNegative = false
        private(set) var firstHasSound = false
        private(set) var othersHaveSound = false
        private(set) var isLoud = false

        mutating func take(_ raw: UnsafeRawBufferPointer, _ start: Int) {
            let (byte2, byte3) = (raw[start + 2], raw[start + 3])
            let (byte4, byte5) = (raw[start + 4], raw[start + 5])
            _ = seen.byte5.insert(byte5)
            let now = Frame(
                second16: raw.word(at: start + 2), third16: raw.word(at: start + 4),
                second24: raw.word(at: start + 3) << 8 | Int(byte5),
                isNew: (seen.byte2.insert(byte2), seen.byte3.insert(byte3), seen.byte4.insert(byte4)))
            if raw.word(at: start) != 0 { firstHasSound = true }
            if now.second16 != 0 || now.third16 != 0 { othersHaveSound = true }
            if max(abs(now.second16), abs(now.third16)) >= L16Probe.loudFrom { isLoud = true }
            if !FormatProbe.isOnlySign(byte2, of: byte3) { secondIsQuiet = false }
            if byte2 != 0 { isWithoutDust = false }
            if now.second24 < 0 { hasNegative = true }
            if let last {
                // At most 2⁴⁸ per step, and a block has fewer than 2⁷ steps: none of this overflows.
                let (a, b) = (now.second16 - last.second16, now.third16 - last.third16)
                let c = now.second24 - last.second24
                second16 += a * a
                third16 += b * b
                second24 += c * c
                steps += 1
                if now.isNew.0, last.isNew.0 { evidence.byte2 += 1 }
                if now.isNew.1, last.isNew.1 { evidence.byte3 += 1 }
                if now.isNew.2, last.isNew.2 { evidence.byte4 += 1 }
            }
            last = now
        }

        private func isDice(_ squares: Int) -> Bool { steps > 0 && squares >= steps * L16Probe.diceFrom }
        var hasDice: Bool { isDice(second16) || isDice(third16) }

        /// On the scale of 16 bits, so that full level counts the same.
        private var second24AsLoud: Int { second24 / 65_536 }

        // MARK: L16?

        /// The second value moves clearly. If its upper byte stood still, it could be L24 with only 8 bits.
        private var secondMoves: Bool {
            seen.byte2.count > 1 && second16 + third16 < second24AsLoud / L16Probe.muchCalmer
        }

        var isCertainlyL16: Bool { !hasDice && secondMoves && evidence.byte3 >= L16Probe.minimumEvidence }

        var looksLikeL16: Bool {
            guard !hasDice else { return false }
            if secondMoves, evidence.byte3 >= L16Probe.soundValues { return true }
            guard secondIsQuiet, second24 > 0 else { return false }
            let isSound = seen.byte5.count >= L16Probe.soundValues
            return (second16 + third16) * (isSound ? L16Probe.calmer : L16Probe.vastlyCalmer) < second24
        }

        // MARK: L24?

        /// In L16 the second value would lie between 0 and 255 all the time, and not only near zero. More
        /// likely it is the sign of the second channel in L24.
        var speaksAgainstL16: Bool { isWithoutDust && hasNegative }

        var isCertainlyL24: Bool {
            if evidence.byte2 >= L16Probe.minimumEvidence, isDice(second16),
               second24AsLoud < second16 / L16Probe.muchCalmer {
                return true
            }
            guard isWithoutDust, evidence.byte4 >= L16Probe.minimumEvidence, isDice(third16) else { return false }
            // If the upper byte of the second channel stands still, this channel moves only by the third value.
            // Then it must be calmer on the same scale.
            let isCalm = seen.byte3.count > 1
                ? second24AsLoud < third16 / L16Probe.muchCalmer : second24 < third16 / L16Probe.muchCalmer
            return isCalm
        }
    }

    /// `false`: it is certainly L24, or for one second it was loud without proof. Then we do not understand
    /// it.
    mutating func take(
        _ raw: UnsafeRawBufferPointer, _ audio: Range<Int>, frames: Int, channels: Int
    ) -> Bool {
        for frame in 0..<frames {
            let start = audio.lowerBound + 2 * channels * frame
            for number in 0..<channels / 3 { triples[number].take(raw, start + 6 * number) }
            self.frames += 1
            // A long packet has several blocks, and the last one ends with it. Otherwise a few jumps would be
            // lost among many calm frames, or the end of the packet would be heard before anybody has checked it.
            let left = frames - 1 - frame
            guard self.frames >= Self.blockFrames, left == 0 || left >= Self.blockFrames else { continue }
            guard endBlock(count: channels / 3) else { return false }
        }
        return true
    }

    private mutating func endBlock(count: Int) -> Bool {
        defer {
            self.frames = 0
            triples = InlineArray(repeating: Triple())
        }
        var (firstHasSound, isLoud, hasDice) = (false, false, false)
        for number in 0..<count {
            let triple = triples[number]
            if triple.isCertainlyL24 { return false }
            if triple.firstHasSound { firstHasSound = true }
            if triple.othersHaveSound { onlyFirst = false }
            if triple.isLoud { isLoud = true }
            if triple.hasDice { hasDice = true }
        }
        if onlyFirst, firstHasSound { isFirstCleared = true }
        if hasDice { blocksWithDice += 1 }
        for number in 0..<count {
            let triple = triples[number]
            if triple.isCertainlyL16 { isProven = true }
            if triple.speaksAgainstL16 { likeL16[number] = 0 }
            if triple.looksLikeL16 { likeL16[number] += 1 }
            if likeL16[number] >= max(Self.provenFrom, blocksWithDice) { isProven = true }
        }
        framesOfSecond += self.frames
        if framesOfSecond >= Self.second {
            framesOfSecond = 0
            likeL16 = InlineArray(repeating: 0)
            blocksWithDice = 0
        }
        isInDoubt = isLoud && !isProven
        if isInDoubt { doubtfulFrames += self.frames }
        return doubtfulFrames < Self.second
    }
}
