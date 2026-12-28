// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Gives a sound like the output of a mixer would. All its memory is there from the beginning, because it runs
/// on the real-time thread.
final class TestSource: BlockSource, @unchecked Sendable {
    private static let capacity = 60_000
    private let value: @Sendable (_ channel: Int, _ frame: Int64) -> Float
    /// Only used by the thread that calls.
    private var frame: Int64 = 0
    private let times = UnsafeMutablePointer<Int64>.allocate(capacity: capacity)
    private let calls = UnsafeMutablePointer<Int64>.allocate(capacity: capacity)
    private let filled = Atomic(0)
    private let isInside = Atomic(false)
    private let holds = Atomic(false)
    private let isHolding = Atomic(false)
    /// How often it was called while it was still busy with another call.
    let overlaps = Atomic(0)
    /// Which thread calls, for the `AllocationCounter`. 0: none has come yet.
    let thread = Atomic<UInt>(0)
    /// It has nothing to give, but leaves -0.9 behind.
    let isEmpty = Atomic(false)

    init(values: @escaping @Sendable (_ channel: Int, _ frame: Int64) -> Float) { value = values }

    convenience init(_ sound: @escaping Sound = sine()) {
        self.init { channel, frame in Float(sound(channel, frame)) / 8_388_608 }
    }

    /// Always the same value. If it begins or ends without a fade, that shows for certain.
    convenience init(constant: Float) { self.init { _, _ in constant } }

    deinit {
        times.deallocate()
        calls.deallocate()
    }

    func fill(_ block: borrowing OutgoingBlock) -> Bool {
        if isInside.exchange(true, ordering: .acquiringAndReleasing) { overlaps.add(1, ordering: .relaxed) }
        defer { isInside.store(false, ordering: .releasing) }
        thread.store(AllocationCounter.currentThread, ordering: .relaxed)
        while holds.load(ordering: .relaxed) {
            isHolding.store(true, ordering: .relaxed)
            usleep(500)
        }
        isHolding.store(false, ordering: .relaxed)
        let count = filled.load(ordering: .relaxed)
        if count < Self.capacity {
            times[count] = block.time
            calls[count] = HostClock.now
            filled.store(count + 1, ordering: .releasing)
        }
        let hasSound = !isEmpty.load(ordering: .relaxed)
        for channel in 0..<block.channels {
            guard let room = block.samples(of: channel) else { continue }
            for i in room.indices { room[i] = hasSound ? value(channel, frame + Int64(i)) : -0.9 }
        }
        frame += Int64(OutgoingBlock.frames)
        return hasSound
    }

    /// How often it was called so far, and for which times.
    var count: Int { filled.load(ordering: .acquiring) }
    var blockTimes: [Int64] { Array(UnsafeBufferPointer(start: times, count: count)) }
    /// When it was called.
    var callTimes: [Int64] { Array(UnsafeBufferPointer(start: calls, count: count)) }

    /// Keeps the next block, and with it the thread that asks for it, until `letGo`. A real source must never do
    /// that. `false`: nobody asked.
    func hold() async -> Bool {
        holds.store(true, ordering: .relaxed)
        return await until { isHolding.load(ordering: .relaxed) }
    }

    func letGo() { holds.store(false, ordering: .relaxed) }

    /// Stops the thread that calls, wherever it is just now, as if the computer had no time for it.
    func suspendThread(for seconds: Double) async {
        guard let thread = pthread_t(bitPattern: thread.load(ordering: .relaxed)) else { return }
        let port = pthread_mach_thread_np(thread)
        await withCheckedContinuation { continuation in
            // On a thread of its own, so that it takes exactly that long.
            run("Suspends") {
                let end = HostClock.now + Int64(seconds * 1e9)
                if thread_suspend(port) == KERN_SUCCESS {
                    mach_wait_until(HostClock.ticks(at: end))
                    thread_resume(port)
                }
                continuation.resume()
            }
        }
    }
}
