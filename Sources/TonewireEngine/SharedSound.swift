// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet
import TonewireShare

/// How what programs play comes from the card to us.
public enum SoundWay: Equatable, Sendable {
    /// The card writes it into a memory that only this app can read. macOS has nothing to ask the user for.
    case shared
    /// At the inputs of the back. That always works, but macOS calls it a microphone.
    case microphone(Obstacle)

    /// Why it does not work without a microphone.
    public enum Obstacle: Equatable, Sendable {
        /// Somebody has chosen that on this computer, for example to compare both ways.
        case chosen
        /// The driver is older than this app.
        case olderCard
        /// It does not share its sound with this app, for this reason. It only does that with the one that
        /// was signed by the same people.
        case refused(String)
        /// The memory cannot be opened, with the number of the system. -1: it looks different from what this
        /// app knows.
        case failed(Int32)
        /// It is open, but the card shows no sign of life in it.
        case lifeless
    }
}

/// The memory that the card writes into. Nobody can write into it from here.
final class SharedMemory: Sendable {
    // Data races: everything that changes in it is atomic, see `tonewire_share.h`.
    nonisolated(unsafe) let start: UnsafeRawPointer

    /// `name`: what the driver has just said. After two seconds nobody can open it any more.
    init(_ name: String) throws(SharingFailure) {
        var memory: UnsafeRawPointer?
        let problem = twOpen(name, &memory)
        guard problem == 0, let memory else {
            throw SharingFailure(.failed(problem), isCertain: problem == TW_OTHER_LAYOUT)
        }
        start = memory
    }

    deinit { twClose(start) }

    /// So many frames have come from programs so far.
    var written: UInt64 { twWritten(start) }
}

struct SharingFailure: Error, Equatable {
    var obstacle: SoundWay.Obstacle
    /// It would be the same the next time.
    var isCertain: Bool

    init(_ obstacle: SoundWay.Obstacle, isCertain: Bool = false) {
        (self.obstacle, self.isCertain) = (obstacle, isCertain)
    }
}

/// Brings what programs play from the memory of the card to a `CardToNetwork`.
///
/// It does what the audio system does at the inputs of the back: it takes every block as soon as its last
/// frame is over, on a real-time thread, and says when the first one was played. So nothing behind it notices
/// which of the two ways the sound has come.
final class SharedSound: Sendable {
    /// If the computer was stuck for longer, the sound goes on from now. Nobody would send it any more.
    private static let forgives = HostClock.ticks(at: 100 * FrameTime.millisecond)
    /// The card shows four signs of life per second. Without them, no block counts.
    private static let lifeless = HostClock.ticks(at: FrameTime.second)
    /// The driver writes where its clock is, and nobody waits for that. It takes less than a microsecond.
    private static let attempts = 20

    private let memory: SharedMemory
    private let toNetwork: CardToNetwork
    private let blocks: BlockCounter
    private let frames: Int64
    private let isClosing = Atomic(false)
    /// In nanoseconds, since somebody last asked.
    private let lateness = Atomic<Int64>(0)

    /// `frames`: so many come at once.
    init(_ memory: SharedMemory, frames: Int, into toNetwork: CardToNetwork, counting blocks: BlockCounter) {
        (self.memory, self.toNetwork, self.blocks) = (memory, toNetwork, blocks)
        self.frames = Int64(min(max(frames, 16), CardToNetwork.frameLimit))
        // The first time in a program, Swift has to calculate them. That should not happen on the thread.
        _ = (Self.forgives, Self.lifeless)
    }

    /// Of a block, in nanoseconds.
    var length: Int { Int(Double(frames) / toNetwork.rate * 1e9) }

    /// 0, or the number of the error. Until `stop` it goes on, even if nobody holds on to it.
    func start() -> Int32 { startThread("Tonewire card", isRealTime: true) { self.run() } }

    /// Returns at once. Perhaps one last block still comes.
    func stop() { isClosing.store(true, ordering: .relaxed) }

    /// How much later than possible a block was taken at most, since somebody last asked.
    func takeLateness() -> Int64 { lateness.exchange(0, ordering: .relaxed) }

    /// Where the clock of the card is: the last point that it has named, and the next one.
    private struct Line {
        var last = TWPoint()
        var next = TWPoint()

        /// `false`: nobody knows yet. Once it has worked, the points from before are still right.
        mutating func look(_ memory: SharedMemory) -> Bool {
            for _ in 0..<SharedSound.attempts {
                if twClock(memory.start, mach_absolute_time(), &last, &next) { return true }
            }
            return next.time > last.time
        }

        private var ticksPerFrame: Double {
            Double(next.time - last.time) / Double(next.frame - last.frame)
        }
        func time(of frame: Int64) -> UInt64 {
            last.time &+ UInt64(bitPattern: Int64((Double(frame - last.frame) * ticksPerFrame).rounded()))
        }
        func frame(at time: UInt64) -> Int64 {
            last.frame + Int64((Double(Int64(bitPattern: time &- last.time)) / ticksPerFrame).rounded(.down))
        }
    }

    private func run() {
        let channels = toNetwork.channels
        let room = UnsafeMutablePointer<Float>.allocate(capacity: Int(frames) * channels)
        defer { room.deallocate() }
        var line = Line()
        while !line.look(memory) {
            if isClosing.load(ordering: .relaxed) { return }
            usleep(500)
        }
        /// The first one of the next block.
        var frame = Int64.min
        while !isClosing.load(ordering: .relaxed) {
            _ = line.look(memory)
            let begin = mach_absolute_time()
            // It begins with a whole block, and it does the same after it was stuck.
            if frame == .min || line.time(of: frame) &+ Self.forgives < begin {
                frame = (line.frame(at: begin) / frames + 1) * frames
            }
            let due = line.time(of: frame + frames)
            mach_wait_until(due)
            let now = mach_absolute_time()
            _ = twRead(memory.start, frame, UInt32(frames), UInt32(channels), room)
            let played = HostClock.time(ofTicks: line.time(of: frame))
            toNetwork.take(frames: Int(frames), at: played) { (UnsafePointer(room + $0), channels) }
            if twIsAlive(memory.start, now &- Self.lifeless) { blocks.add() }
            lateness.max(HostClock.time(ofTicks: now) - HostClock.time(ofTicks: due), ordering: .relaxed)
            frame += frames
        }
    }
}
