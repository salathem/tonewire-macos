// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization

/// Counts how often a thread allocates or frees memory, with the hook of the memory system (`malloc_logger`).
package enum AllocationCounter {
    private typealias Hook = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    private static let thread = Atomic<UInt>(0)
    private static let count = Atomic(0)
    /// The hook is valid for the whole program, so only one may count at a time.
    private static let isTaken = Atomic(false)

    /// The running thread, as a number for `count(on:while:)`.
    package static var currentThread: UInt { UInt(bitPattern: pthread_self()) }

    package static func count(_ body: () -> Void) -> Int {
        while !take() { usleep(1000) }
        let old = begin(on: currentThread)
        body()
        return end(old)
    }

    /// The same for another thread, as long as `body` runs.
    package static func count(on thread: UInt, while body: () async -> Void) async -> Int {
        while !take() { try? await Task.sleep(for: .milliseconds(5)) }
        let old = begin(on: thread)
        await body()
        return end(old)
    }

    private static func take() -> Bool {
        isTaken.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
    }

    private static var place: UnsafeMutablePointer<Hook?> {
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        return dlsym(everywhere, "malloc_logger")!.assumingMemoryBound(to: Hook?.self)
    }

    private static func begin(on counted: UInt) -> Hook? {
        let old = place.pointee
        count.store(0, ordering: .relaxed)
        thread.store(counted, ordering: .relaxed)
        place.pointee = { kind, _, _, _, _, _ in
            // 2: memory was allocated, 4: it was freed.
            let isCounted = AllocationCounter.currentThread == AllocationCounter.thread.load(ordering: .relaxed)
            if kind & 6 != 0, isCounted { AllocationCounter.count.add(1, ordering: .relaxed) }
        }
        return old
    }

    private static func end(_ old: Hook?) -> Int {
        place.pointee = old
        thread.store(0, ordering: .relaxed)
        defer { isTaken.store(false, ordering: .releasing) }
        return count.load(ordering: .relaxed)
    }
}
