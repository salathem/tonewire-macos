// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireCore

/// Carries sound from one real-time thread to another that has a clock and a rate of its own. `NetworkToCard` and
/// `CardToNetwork` are two thin covers around it.
///
/// One side writes blocks into the `ring`, the other one asks for blocks at its own times. Both only say when a
/// frame is recorded or played, on the `HostClock`. Neither ever waits for the other, or allocates memory.
///
/// **It never clicks.** Every output has a fade of its own, 5 ms long. It closes when sound is missing, when the
/// delay changes, or when somebody connects this output to another channel. Everything begins from silence. As the
/// place is found only once per block, all outputs stay together to the frame.
final class ClockBridge: Sendable {
    private struct Output: BitwiseCopyable {
        /// What is heard now, and how much of it.
        var channel = Patch.nothing
        var fade = Fade()
        /// The same before the last block that somebody has read.
        var channelBefore = Patch.nothing
        var fadeBefore = Fade()
        /// The number of that block, and what the output was connected to when it began.
        var block = 0
        var wanted = Patch.nothing
    }

    private struct Reader {
        var position: ReadingPosition
        var frames = 0
        /// For so many frames of this block there is a place.
        var found = 0
        /// The number of this block. It begins above zero, so whoever has never asked has also missed the one before.
        var block = 2
    }

    static let outputLimit = Patch.limit
    /// Larger blocks stay silent. Core Audio does not usually ask for more.
    static let frameLimit = 4096
    static let shortestMinimum = 3 * FrameTime.millisecond
    /// Whoever wants an exact delay may have less.
    static let shortestExactMinimum = FrameTime.millisecond
    static let usualLongestMinimum = 100 * FrameTime.millisecond
    /// If the reader has not asked for anything for so long, it does not run.
    private static let restsAfter = FrameTime.second / 2

    let ring: SoundRing
    let patch = Patch()
    private let converter: Converter
    private let gate = Gate()

    // Data races: all of these belong to whoever is inside `gate`.
    private nonisolated(unsafe) let reader: UnsafeMutablePointer<Reader>
    private nonisolated(unsafe) let outputs: UnsafeMutablePointer<Output>
    private nonisolated(unsafe) let places: UnsafeMutablePointer<Int>
    private nonisolated(unsafe) let fractions: UnsafeMutablePointer<Double>

    private let minimum = Atomic(ClockBridge.shortestMinimum)
    let longestMinimum: Int64
    private let isExact = Atomic(false)
    private let startsOver = Atomic(false)
    private let dropouts = Atomic(0)
    /// In nanoseconds, since somebody last asked. `max`: nothing has been playing.
    private let least = Atomic(Int64.max)
    /// See `ReadingPosition.neededFrame`.
    private let neededFrame = Atomic(-1)
    /// -1: nothing is playing.
    private let delay = Atomic<Int64>(-1)
    private let lastAsked = Atomic<Int64>(0)

    /// `nil`: a rate outside of `SoundRing.rates`, or less than 1 or more than 128 channels.
    ///
    /// `longestMinimum`: nobody will ask for more. The longer it is, the more memory it needs.
    init?(
        from rate: Double, channels: Int, to readerRate: Double,
        longestMinimum: Int64 = ClockBridge.usualLongestMinimum
    ) {
        guard SoundRing.rates.contains(rate), SoundRing.rates.contains(readerRate) else { return nil }
        converter = Converter(from: rate, to: readerRate)
        let half = converter.half
        guard let ring = SoundRing(
            rate: rate, channels: channels, margin: 2 * half, longest: Double(longestMinimum) / 1e9)
        else { return nil }
        self.longestMinimum = longestMinimum
        self.ring = ring
        reader = .allocate(capacity: 1)
        reader.initialize(to: Reader(position: ReadingPosition(from: ring, to: readerRate, half: half)))
        outputs = .allocate(capacity: Self.outputLimit)
        outputs.initialize(repeating: Output(), count: Self.outputLimit)
        places = .allocate(capacity: Self.frameLimit)
        places.initialize(repeating: 0, count: Self.frameLimit)
        fractions = .allocate(capacity: Self.frameLimit)
        fractions.initialize(repeating: 0, count: Self.frameLimit)
    }

    deinit {
        reader.deallocate()
        outputs.deallocate()
        places.deallocate()
        fractions.deallocate()
    }

    // MARK: - The reader
    // On a real-time thread, in this order: `beginReading`, `find` once per block, `read` for every output,
    // `endReading`.

    /// `false`: somebody else is reading right now. After `true`, `endReading` must follow.
    func beginReading() -> Bool { gate.enter() }
    func endReading() { gate.leave() }

    /// The number of the block that was found last.
    var block: Int { reader.pointee.block }
    var fadeFrames: Int { reader.pointee.position.fadeFrames }

    /// Finds the places for the next `frames` frames. The first one is played at `time`; 0: unknown, then it is
    /// played now.
    func find(frames: Int, at time: Int64, now: Int64) {
        let r = reader
        r.pointee.frames = frames
        r.pointee.found = 0
        r.pointee.block += 1
        lastAsked.store(now, ordering: .relaxed)
        guard frames > 0, frames <= Self.frameLimit else { return }
        if startsOver.exchange(false, ordering: .relaxed) { r.pointee.position.startOver() }
        r.pointee.found = r.pointee.position.advance(
            by: frames, at: time > 0 ? time : now, minimum: Double(minimum.load(ordering: .relaxed)) / 1e9,
            isExact: isExact.load(ordering: .relaxed), through: ring, places, fractions)
        let isPlaying = r.pointee.position.phase == .playing
        delay.store(isPlaying ? Int64(r.pointee.position.delay * 1e9) : -1, ordering: .relaxed)
        dropouts.store(r.pointee.position.dropouts, ordering: .relaxed)
        neededFrame.store(r.pointee.position.neededFrame, ordering: .relaxed)
        if let reserve = r.pointee.position.reserve { least.min(Int64(reserve * 1e9), ordering: .relaxed) }
    }

    /// Fills all frames of the block for one output, with silence if there is no sound. The same output may be read
    /// more than once per block. `isOpen`: whether it may be heard. Otherwise it fades out.
    func read(_ output: Int, into target: UnsafeMutablePointer<Float>, stride: Int, isOpen: Bool = true) {
        let r = reader
        let frames = r.pointee.frames
        guard stride > 0, frames > 0 else { return }
        guard (0..<Self.outputLimit).contains(output) else { return silence(target, stride, 0..<frames) }
        var o = outputs[output]
        if o.block == r.pointee.block {
            (o.channel, o.fade) = (o.channelBefore, o.fadeBefore)
        } else {
            // Whoever was not there for the block before begins from silence.
            if o.block != r.pointee.block - 1 { o.fade = Fade() }
            (o.channelBefore, o.fadeBefore, o.block) = (o.channel, o.fade, r.pointee.block)
            o.wanted = patch.source(of: output)
        }
        let isPlaying = r.pointee.position.phase == .playing
        let steps = r.pointee.position.fadeFrames
        var frame = 0
        while frame < frames {
            if o.fade.isClosed {
                // Only now the other channel may come. So the sounds of two channels never stick together.
                o.channel = o.wanted
                guard isPlaying, isOpen, (0..<ring.channels).contains(o.wanted) else { break }
            }
            guard frame < r.pointee.found else {
                o.fade = Fade()
                break
            }
            let goesUp = isPlaying && isOpen && o.channel == o.wanted
            let isSteady = goesUp && o.fade.isOpen(after: steps)
            let left = goesUp ? steps - o.fade.step : o.fade.step
            let count = min(r.pointee.found - frame, isSteady ? .max : left)
            converter.convert(
                ring.samples(of: o.channel), mask: ring.size - 1, at: places + frame, fractions + frame,
                count: count, into: target + frame * stride, stride: stride)
            if !isSteady {
                for i in frame..<frame + count { target[i * stride] *= o.fade.move(up: goesUp, of: steps) }
            }
            frame += count
        }
        silence(target, stride, frame..<frames)
        outputs[output] = o
    }

    private func silence(_ target: UnsafeMutablePointer<Float>, _ stride: Int, _ frames: Range<Int>) {
        for frame in frames { target[frame * stride] = 0 }
    }

    /// For the writer, while it writes a block: the reader would have needed it before.
    var isTooLate: Bool { ring.frame.map { $0 <= neededFrame.load(ordering: .relaxed) } ?? false }

    // MARK: - From any thread

    var minimumDelay: Int64 {
        get { minimum.load(ordering: .relaxed) }
        set {
            let shortest = isMinimumExact ? Self.shortestExactMinimum : Self.shortestMinimum
            minimum.store(min(max(newValue, shortest), longestMinimum), ordering: .relaxed)
        }
    }

    var isMinimumExact: Bool {
        get { isExact.load(ordering: .relaxed) }
        set { isExact.store(newValue, ordering: .relaxed) }
    }

    func startOver() { startsOver.store(true, ordering: .relaxed) }

    func takeLeastReserve() -> Int64? {
        let least = least.exchange(.max, ordering: .relaxed)
        return least == .max ? nil : least
    }

    func status(at now: Int64) -> BufferStatus {
        let delay = delay.load(ordering: .relaxed)
        let isAsked = now &- lastAsked.load(ordering: .relaxed) < Self.restsAfter
        return BufferStatus(
            dropouts: dropouts.load(ordering: .relaxed), delay: delay >= 0 && isAsked ? delay : nil)
    }
}
