// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Decides which frames of a `SoundRing` the reader gets next. Only calculates, on the thread of the reader.
///
/// **Where it reads.** Both sides say when a frame is recorded or played. So a sound always comes out exactly
/// `delay` later than it went in, in all channels the same. The delay must be so large that everything is there
/// by the end of a block. How much was missing at most it measures for a quarter of a second before it begins.
///
/// **Clocks.** If they run at different speeds, it reads at most 300 millionths faster or slower. Nobody hears
/// that. If something comes too late all the same, it takes more delay after that.
///
/// **If sound is missing,** it turns around: for 5 ms it gives what it gave before, backwards, and everybody fades
/// out over that. Then it is silent, and begins again as soon as it can. So the ring must keep these 5 ms.
struct ReadingPosition {
    enum Phase { case silent, playing, leaving }

    private static let measuredFor = 0.25
    /// So much more than what was missing at most until then.
    private static let reserve = 0.002
    /// The same if somebody has chosen the delay himself. The real reserve is then in what he has chosen.
    private static let exactReserve = 0.0001
    private static let (moreAtOnce, moreAtMost) = (0.003, 0.017)
    /// If the sound is that much older than what is asked for, there is none any more.
    private static let goneAfter = 0.5
    /// If it has not found its place for so long although there is sound, what it has measured is worth nothing any
    /// more. Not sooner: a `Receiver` needs two seconds to find out that a stream is late for good.
    private static let patience = 3 * FrameTime.second
    private static let speedLimit = 300e-6
    /// If it is further away from its place than this, the way has become another one.
    private static let furthest = 0.003

    /// Of the ring, and of the reader.
    private let rate, readerRate: Double
    /// What the converter needs on each side.
    private let half: Int
    /// The ring always keeps so many of the newest frames, and this many before the place where it reads.
    private let kept, back: Int
    let fadeFrames: Int

    // What anybody may want to know.
    private(set) var phase = Phase.silent
    /// How often sound was missing.
    private(set) var dropouts = 0
    /// In seconds.
    private(set) var delay = 0.0
    /// How much sound was still there after this block was taken, in seconds. The next one has to come before that
    /// is used up. 0: sound was missing, for whatever reason. `nil`: nothing was playing.
    private(set) var reserve: Double?

    /// The last frame it would have needed when sound was missing. What comes up to there comes too late.
    private(set) var neededFrame = -1

    // What the writer has brought.
    private var newest = SoundRing.Block()
    /// The first frame of this run, and the one after the last.
    private var beginning = 0, end = 0
    /// The ring has nothing older that may still be used.
    private var oldest = 0

    // What was measured.
    /// `nil`: it begins with the next block.
    private var since: Int64?
    /// How much later than the end of the newest frame a block of the reader began at most, in seconds.
    private var lag = -Double.infinity
    /// The longest blocks of both sides, in seconds.
    private var longestRead = 0.0, longestWritten = 0.0
    /// Something came too late after that, and this much was missing at most since then.
    private var isLate = false
    private var missingThen = 0.0
    /// So it gets this on top, until nothing comes at all for half a second.
    private var extra = 0.0
    /// The delay it needs, if nobody asks for more.
    private var needed = 0.0
    private var waitingSince: Int64?

    // Where it is.
    /// Then the next block of the reader should begin. `nil`: nobody knows yet.
    private var nextTime: Int64?
    /// What the next frame of the reader gets: this frame of the ring and a part of the way to the one after it.
    private var place = 0, fraction = 0.0
    private var speed = 0.0
    /// So many frames of the ring are one of the reader.
    private var step: Double
    /// So many frames are still to fade out.
    private var remaining = 0
    /// Frames of the reader since it last played.
    private var silence = Int.max / 2

    init(from ring: SoundRing, to readerRate: Double, half: Int) {
        rate = ring.rate
        self.readerRate = readerRate
        self.half = half
        kept = ring.size / 2
        back = Int((0.005 * ring.rate).rounded(.up)) + 2
        fadeFrames = Int((0.005 * readerRate).rounded(.up))
        step = ring.rate / readerRate
    }

    /// Finds the places for the next frames of the reader, of which the first one is played at `time`. The result is
    /// how many it has found. After these there is silence.
    ///
    /// - Parameters:
    ///   - minimum: the delay should not be shorter than this, in seconds.
    ///   - isExact: somebody wants exactly this one. Then nothing is added in advance, only after sound was
    ///     really missing.
    mutating func advance(
        by frames: Int, at time: Int64, minimum: Double, isExact: Bool = false, through ring: SoundRing,
        _ places: UnsafeMutablePointer<Int>, _ fractions: UnsafeMutablePointer<Double>
    ) -> Int {
        let duration = Double(frames) / readerRate
        reserve = nil
        if phase == .leaving, remaining == 0 { phase = .silent }
        noticePause(before: time, duration)
        takeBlocks(of: ring)
        longestRead = max(longestRead, duration)
        decide(frames, time, duration, minimum, isExact)
        silence = phase == .playing ? 0 : min(silence, Int.max / 2) + frames
        switch phase {
        case .silent:
            return 0
        case .playing:
            for i in 0..<frames { (places[i], fractions[i]) = split(fraction + Double(i) * step) }
            (place, fraction) = split(fraction + Double(frames) * step)
            return frames
        case .leaving:
            // It begins with the one that was heard last.
            let count = min(frames, remaining)
            for i in 0..<count { (places[i], fractions[i]) = split(fraction - Double(i + 1) * step) }
            (place, fraction) = split(fraction - Double(count) * step)
            remaining -= count
            return count
        }
    }

    private func split(_ way: Double) -> (Int, Double) {
        let whole = way.rounded(.down)
        return (place + Int(whole), way - whole)
    }

    /// One of the two sides has stopped, and will go on with blocks of another size. What was measured before
    /// is worth nothing for that, and what was missing neither. It measures anew from the next block of the
    /// writer on.
    mutating func startOver() {
        if phase == .playing { leave() }
        newest.frames = 0
        (since, extra, longestRead, isLate) = (nil, 0, 0, false)
    }

    private mutating func leave() {
        phase = .leaving
        remaining = fadeFrames
    }

    private mutating func noticePause(before time: Int64, _ duration: Double) {
        defer { nextTime = time &+ Int64(duration * 1e9) }
        guard let nextTime else { return }
        let jump = seconds(from: nextTime, to: time)
        guard abs(jump) > duration / 2 + 0.001 else { return }
        // The writer cannot help it. So it is no dropout.
        if jump >= 0.9 * duration {
            // At least one block was left out, and nobody knows what was heard instead. So there is nothing to fade
            // out, and it begins from silence.
            phase = .silent
        } else if phase == .playing {
            leave()
        }
        (since, longestRead) = (nil, 0)
    }

    private mutating func takeBlocks(of ring: SoundRing) {
        while let block = ring.takeBlock() {
            if block.run != newest.run {
                loseSound()
                beginning = block.frame
                since = nil
            }
            newest = block
            end = block.frame + block.frames
        }
        // As long as it does not play, the newest frames are enough. The ring must never stay full.
        switch phase {
        case .silent: oldest = max(oldest, end - kept)
        case .playing: oldest = max(oldest, min(end - kept, place - half - back))
        case .leaving: break
        }
        ring.free(before: oldest)
    }

    private mutating func loseSound() {
        guard phase == .playing else { return }
        dropouts += 1
        reserve = 0
        leave()
    }

    private mutating func decide(
        _ frames: Int, _ time: Int64, _ duration: Double, _ minimum: Double, _ isExact: Bool
    ) {
        guard newest.frames > 0 else { return }
        let written = Double(newest.frames) / rate
        // So much later than the newest frame ends this block begins. At its end, `duration` more is missing.
        let lag = seconds(from: newest.time, to: time) - written
        guard lag + duration < Self.goneAfter else {
            // Nothing comes any more. When it comes back, the extra delay starts again too: one bad minute should
            // not make everything later for the whole evening.
            loseSound()
            (since, extra, longestRead) = (nil, 0, 0)
            return
        }
        guard phase != .playing else { return goOn(frames, time, duration, minimum, lag) }

        if let since, seconds(from: since, to: time) >= Self.measuredFor {
            if written > longestWritten { self.since = nil }
        }
        guard let since else {
            (since, self.lag, longestWritten) = (time, lag, written)
            (isLate, missingThen, waitingSince) = (false, -.infinity, nil)
            return
        }
        guard seconds(from: since, to: time) >= Self.measuredFor else {
            self.lag = max(self.lag, lag)
            longestWritten = max(longestWritten, written)
            return
        }
        if isLate { missingThen = max(missingThen, lag + duration) }
        guard phase == .silent else { return }
        begin(frames, time, minimum, isExact)
    }

    private mutating func begin(_ frames: Int, _ time: Int64, _ minimum: Double, _ isExact: Bool) {
        let missing = lag + longestRead
        let inAdvance = isExact ? Self.exactReserve : Self.reserve
        let more = missingThen - missing - inAdvance
        var extra = extra
        if isLate, more <= Self.moreAtMost {
            // If it has been missing for half a second, it is no exception any more. Then it takes all it needs.
            let atOnce = Double(silence) > readerRate / 2 ? Self.moreAtMost : Self.moreAtOnce
            extra = min(Self.moreAtMost, extra + min(max(0, more - extra) + 0.0005, atOnce))
        }
        // It only looks once per block. In between, a little more may be missing.
        let between = isExact ? 0 : min(longestRead, longestWritten)
        let needed = missing + between + Double(half + 1) / rate + inAdvance + extra
        let delay = max(needed, minimum)
        let target = target(at: time, delay)
        let whole = target.rounded(.down)
        let (place, fraction) = (Int(whole), target - whole)
        let last = place + Int(fraction + Double(frames - 1) * rate / readerRate) + half
        guard place - half >= max(beginning, oldest), last < end else {
            // Not everything is there yet.
            let waiting = waitingSince ?? time
            waitingSince = waiting
            if time &- waiting > Self.patience { since = nil }
            return
        }
        (self.needed, self.delay, self.extra) = (needed, delay, extra)
        (self.place, self.fraction, speed, step) = (place, fraction, 0, rate / readerRate)
        (isLate, waitingSince, phase) = (false, nil, .playing)
        reserve = Double(end - last - 1) / rate
    }

    private mutating func goOn(
        _ frames: Int, _ time: Int64, _ duration: Double, _ minimum: Double, _ lag: Double
    ) {
        // Somebody has changed the minimum.
        guard max(needed, minimum) == delay else { return leave() }
        let deviation = (target(at: time, delay) - Double(place) - fraction) / rate
        guard abs(deviation) < Self.furthest else {
            since = nil
            return loseSound()
        }
        // Made up for in two seconds, and never suddenly.
        let aim = min(max(deviation * 0.5, -Self.speedLimit), Self.speedLimit)
        let speed = speed + (aim - speed) * min(1, duration / 0.25)
        let step = rate / readerRate * (1 + speed)
        let last = place + Int(fraction + Double(frames - 1) * step) + half
        guard last < end else {
            // Too late. By how much shows only when it is there.
            (isLate, missingThen, neededFrame) = (true, lag + duration, last)
            return loseSound()
        }
        reserve = Double(end - last - 1) / rate
        (self.speed, self.step) = (speed, step)
    }

    /// Which frame was recorded `delay` before this time.
    private func target(at time: Int64, _ delay: Double) -> Double {
        Double(newest.frame) + (seconds(from: newest.time, to: time) - delay) * rate
    }
}
