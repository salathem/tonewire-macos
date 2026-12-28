// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization

/// The memory between two real-time threads, and everything that the writing one does with it.
///
/// Every channel has a ring of its own. The writer puts a block into all of them and says when its first frame was
/// recorded. The reader takes blocks as they come and says which frames it no longer needs. Neither ever waits.
///
/// **A channel in trouble stays alone.** If it brings something that is no number, or if it is left out, only this
/// channel fades out, with the sound before it played backwards. When it is fine again, it fades in. All of that
/// happens before anybody calculates with it: a single wrong number would otherwise spread over many frames.
final class SoundRing: Sendable {
    /// What was written at once. Within one run the frames follow each other without a gap.
    struct Block: BitwiseCopyable {
        var run = 0
        /// Counts on, and is also the place in the ring.
        var frame = 0
        var frames = 0
        /// When the first frame was recorded.
        var time: Int64 = 0
    }

    private struct Channel: BitwiseCopyable {
        var fade = Fade()
        /// Above 0 it fades out, with this frame before `mirror`.
        var mirrored = 0
        var mirror = 0
        /// Here it last began to fade in. It was silent before that.
        var playsFrom = 0
        /// It brought something usable in this block.
        var isGood = false
    }

    private struct Writer {
        var block = Block()
        var frame = 0
        var run = 1
        /// Then the next block should begin. `nil`: nobody knows yet.
        var nextTime: Int64?
        /// Nothing before this block belongs to the same run.
        var isNewRun = true
        var hasRoom = false
        var isWriting = false
    }

    static let rates = 8000.0...192_000
    static let channelLimit = 128
    static let frameLimit = 4096
    /// So many blocks may lie there before somebody takes them.
    private static let blockLimit = 2048
    /// Nothing that is sound gets anywhere near this. Without a limit the sums of the converter could become
    /// infinite.
    private static let loudest: Float = 1e30

    let rate: Double
    let channels: Int
    /// How many frames it holds: at least 0.33 seconds.
    let size: Int
    /// So many frames stand once more behind the end. So the converter always finds what it needs in one piece.
    private let margin: Int
    private let fadeFrames: Int
    private let gate = Gate()

    // Data races: `writer` and `states` belong to whoever is inside `gate`. A place in `sound` and `blocks` belongs
    // to the writer until `written` goes past it, then to the reader until `free` or `taken` do. Each of them is
    // stored with releasing and loaded with acquiring.
    private nonisolated(unsafe) let writer: UnsafeMutablePointer<Writer>
    private nonisolated(unsafe) let states: UnsafeMutablePointer<Channel>
    private nonisolated(unsafe) let sound: UnsafeMutablePointer<Float>
    /// By channel: so many frames still have to be silent until nothing old is left in it. After that nobody
    /// touches it.
    private nonisolated(unsafe) let rests: UnsafeMutablePointer<Int>
    private nonisolated(unsafe) let blocks: UnsafeMutablePointer<Block>
    private let written = Atomic(0)
    private let taken = Atomic(0)
    /// The reader no longer needs anything before this frame.
    private let free = Atomic(0)

    /// `nil`: no such rate, or no such number of channels.
    ///
    /// `longest`: the reader may be so many seconds behind.
    init?(rate: Double, channels: Int, margin: Int, longest: Double = 0.1) {
        guard Self.rates.contains(rate), (1...Self.channelLimit).contains(channels) else { return nil }
        self.rate = rate
        self.channels = channels
        self.margin = margin
        fadeFrames = Int((0.005 * rate).rounded(.up))
        var size = 1 << 14
        // Half of it is for the reader, and the writer needs some room in front of him.
        while Double(size) < max(0.33, 2 * longest + 0.13) * rate { size *= 2 }
        self.size = size
        writer = .allocate(capacity: 1)
        writer.initialize(to: Writer())
        states = .allocate(capacity: channels)
        states.initialize(repeating: Channel(), count: channels)
        // Zero from the beginning, and the system only gives real memory for what somebody uses.
        let count = channels * (size + margin)
        sound = calloc(count, MemoryLayout<Float>.stride)!.bindMemory(to: Float.self, capacity: count)
        rests = .allocate(capacity: channels)
        rests.initialize(repeating: 0, count: channels)
        blocks = .allocate(capacity: Self.blockLimit)
        blocks.initialize(repeating: Block(), count: Self.blockLimit)
    }

    deinit {
        writer.deallocate()
        states.deallocate()
        Darwin.free(sound)
        rests.deallocate()
        blocks.deallocate()
    }

    /// One channel, from frame 0 of the ring.
    func samples(of channel: Int) -> UnsafeMutablePointer<Float> { sound + channel * (size + margin) }

    // MARK: - The writer
    // In this order for every block, on a real-time thread.

    /// `false`: that is no block, or somebody else is writing right now. After `true`, `end` must follow.
    ///
    /// `time` is when its first frame was recorded. 0: unknown, then the last one was recorded just now.
    func begin(frames: Int, time: Int64, now: Int64) -> Bool {
        guard frames > 0, frames <= Self.frameLimit, gate.enter() else { return false }
        let w = writer
        let duration = Int64(Double(frames) / rate * 1e9)
        let time = time > 0 ? time : now &- duration
        if let next = w.pointee.nextTime,
           abs(seconds(from: next, to: time)) >= max(0.001, 0.75 * Double(frames) / rate) {
            // Something is missing in between, so nothing fits together any more.
            startNewRun()
        }
        w.pointee.nextTime = time &+ duration
        let frame = w.pointee.frame
        w.pointee.hasRoom = frame + frames - free.load(ordering: .acquiring) <= size
            && written.load(ordering: .relaxed) - taken.load(ordering: .acquiring) < Self.blockLimit
        // If nobody takes anything, it is thrown away. But the level still counts.
        if !w.pointee.hasRoom { startNewRun() }
        w.pointee.block = Block(run: w.pointee.run, frame: frame, frames: frames, time: time)
        w.pointee.isWriting = true
        for channel in 0..<channels {
            states[channel].isGood = false
            // The reader fades in by itself at the beginning of a run.
            guard w.pointee.isNewRun else { continue }
            states[channel] = Channel(fade: .open(after: fadeFrames), playsFrom: frame)
        }
        return true
    }

    private func startNewRun() {
        writer.pointee.run += 1
        writer.pointee.isNewRun = true
    }

    /// `stride` is the distance to the next sample of this channel. The result is the highest level, or 0 if the
    /// block could not be used. What is not written until `end` counts as missing.
    @discardableResult
    func write(_ channel: Int, from source: UnsafePointer<Float>, stride: Int) -> Float {
        guard writer.pointee.isWriting, (0..<channels).contains(channel), stride > 0 else { return 0 }
        let block = writer.pointee.block
        var peak: Float = 0
        var isGood = true
        guard writer.pointee.hasRoom else {
            Self.measure(source, stride, block.frames, &peak, &isGood)
            return isGood ? peak : 0
        }
        let ring = samples(of: channel)
        var done = 0
        while done < block.frames {
            let place = (block.frame + done) & (size - 1)
            let count = min(block.frames - done, size - place)
            if stride == 1 {
                (ring + place).update(from: source + done, count: count)
            } else {
                for i in 0..<count { ring[place + i] = source[(done + i) * stride] }
            }
            Self.measure(ring + place, 1, count, &peak, &isGood)
            done += count
        }
        states[channel].isGood = isGood
        rests[channel] = size
        if isGood { repeatBeginning(of: ring) }
        return isGood ? peak : 0
    }

    /// Silence on purpose, by somebody who has already faded out and will fade in again.
    func writeSilence(_ channel: Int) {
        guard writer.pointee.isWriting, writer.pointee.hasRoom, (0..<channels).contains(channel) else { return }
        let ring = samples(of: channel)
        for frame in frames(of: writer.pointee.block) { ring[frame & (size - 1)] = 0 }
        states[channel].isGood = true
        rests[channel] = size
        repeatBeginning(of: ring)
    }

    /// Nobody uses this channel at the moment. It fades out like one that is missing. Once it has been silent all
    /// the way round, it is not touched any more until somebody writes into it again.
    func leaveOut(_ channel: Int) {
        guard writer.pointee.isWriting, writer.pointee.hasRoom, (0..<channels).contains(channel) else { return }
        if rests[channel] > 0 { rests[channel] -= writer.pointee.block.frames }
        if rests[channel] <= 0 { rests[channel] = Self.untouched }
    }
    private static let untouched = -1

    /// The writer will soon use this channel for the first time. If its memory is already there then, a real-time
    /// thread need not wait for the system. Only as long as nobody has ever used it.
    func prepare(_ channel: Int) {
        let samples = samples(of: channel)
        for frame in stride(from: 0, to: size + margin, by: 4096) { samples[frame] = 0 }
    }

    func end() {
        let w = writer
        guard w.pointee.isWriting else { return }
        w.pointee.isWriting = false
        defer { gate.leave() }
        guard w.pointee.hasRoom else { return }
        for channel in 0..<channels where rests[channel] != Self.untouched {
            let state = states[channel]
            if !state.isGood || state.mirrored > 0 || !state.fade.isOpen(after: fadeFrames) { smooth(channel) }
        }
        let number = written.load(ordering: .relaxed)
        blocks[number % Self.blockLimit] = w.pointee.block
        written.store(number + 1, ordering: .releasing)
        w.pointee.frame += w.pointee.block.frames
        w.pointee.isNewRun = false
    }

    /// Fades a channel out, or in again. What is in the ring while it fades out is of no use and is overwritten.
    private func smooth(_ channel: Int) {
        let ring = samples(of: channel)
        let mask = size - 1
        var state = states[channel]
        let frames = frames(of: writer.pointee.block)
        if !state.isGood, state.mirrored == 0, !state.fade.isClosed {
            // What is in the ring is already faded. So a fade-out always starts fully open.
            (state.fade, state.mirrored, state.mirror) = (.open(after: fadeFrames), 1, frames.lowerBound)
        }
        for frame in frames {
            if state.mirrored > 0 {
                let source = state.mirror - state.mirrored
                let level = state.fade.move(up: false, of: fadeFrames)
                ring[frame & mask] = source >= state.playsFrom ? ring[source & mask] * level : 0
                state.mirrored = state.fade.isClosed ? 0 : state.mirrored + 1
            } else if state.isGood {
                if state.fade.isClosed { state.playsFrom = frame }
                ring[frame & mask] *= state.fade.move(up: true, of: fadeFrames)
            } else {
                ring[frame & mask] = 0
            }
        }
        states[channel] = state
        repeatBeginning(of: ring)
    }

    private func frames(of block: Block) -> Range<Int> { block.frame..<block.frame + block.frames }

    /// If the block has touched the first frames of the ring, these also belong behind its end. Only these: the
    /// reader may just be using the ones next to them.
    private func repeatBeginning(of ring: UnsafeMutablePointer<Float>) {
        let block = writer.pointee.block
        let place = block.frame & (size - 1)
        let end = place + block.frames
        if place < margin { (ring + size + place).update(from: ring + place, count: min(end, margin) - place) }
        if end > size { (ring + size).update(from: ring, count: min(end - size, margin)) }
    }

    /// The highest level, and whether all of it is sound. Only what is comparable counts as good: nothing that is
    /// no number ever is.
    private static func measure(
        _ sound: UnsafePointer<Float>, _ stride: Int, _ count: Int, _ peak: inout Float, _ isGood: inout Bool
    ) {
        var i = 0
        if stride == 1 {
            var highest = SIMD8<Float>.zero
            var good = SIMDMask<SIMD8<Int32>>(repeating: true)
            let raw = UnsafeRawPointer(sound)
            while i + 8 <= count {
                let value = raw.loadUnaligned(fromByteOffset: i * 4, as: SIMD8<Float>.self)
                let level = value.replacing(with: -value, where: value .< 0)
                good = good .& (level .<= loudest)
                highest.replace(with: level, where: level .> highest)
                i += 8
            }
            peak = max(peak, highest.max())
            if !all(good) { isGood = false }
        }
        while i < count {
            let level = abs(sound[i * stride])
            if !(level <= loudest) { isGood = false }
            if level > peak { peak = level }
            i += 1
        }
    }

    // MARK: - The reader

    /// The first frame of the block that is being written. `nil`: it does not go on where the last one ended.
    var frame: Int? {
        writer.pointee.isWriting && writer.pointee.hasRoom && !writer.pointee.isNewRun
            ? writer.pointee.block.frame : nil
    }

    /// The next block that nobody has taken yet.
    func takeBlock() -> Block? {
        let number = taken.load(ordering: .relaxed)
        guard number < written.load(ordering: .acquiring) else { return nil }
        let block = blocks[number % Self.blockLimit]
        taken.store(number + 1, ordering: .releasing)
        return block
    }

    /// From now on the writer may use everything before this frame again.
    func free(before frame: Int) { free.store(frame, ordering: .releasing) }
}
