// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireCore
@testable import TonewireNet

/// Everything over the loopback interface, in real time. One after the other, so that they do not disturb
/// each other.
@Suite(.serialized, .inRealTime) enum LoopbackTests {}

/// Runs the tests on a thread of their own. The tests of the core keep all others busy for a long time, and a
/// test that watches a clock would only get its turn when they are done.
struct RealTimeTrait: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await withTaskExecutorPreference(OwnThread.shared) { try await function() }
    }
}

extension Trait where Self == RealTimeTrait {
    static var inRealTime: Self { Self() }
}

private final class OwnThread: TaskExecutor {
    static let shared = OwnThread()
    private let jobs = Mutex<[UnownedJob]>([])
    private let waker = Waker()

    private init() {
        run("Tests", isRealTime: false) { [self] in
            while true {
                while let job = jobs.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
                    job.runSynchronously(on: asUnownedTaskExecutor())
                }
                waker.wait(atMost: 100)
            }
        }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        jobs.withLock { $0.append(job) }
        waker.wake()
    }
}

/// A thread of a test. Without it the test would mean nothing.
func run(_ name: StaticString, isRealTime: Bool = true, _ work: @escaping @Sendable () -> Void) {
    let error = startThread(name, isRealTime: isRealTime, work)
    precondition(error == 0, "The system has no thread left: \(error)")
}

/// Waits until it is true. `false`: it took too long.
func until(_ seconds: Double = 5, _ isTrue: () -> Bool) async -> Bool {
    let end = HostClock.now + Int64(seconds * 1e9)
    while !isTrue() {
        if HostClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}

/// Only where there is no event to wait for, for example because nothing must happen.
func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

/// Finds out how late a real-time thread is on this computer at the moment. If other programs have too much to
/// do, a dropout is not our fault, and the measurement does not count.
final class Witness: Sendable {
    private let latest = Atomic<Int64>(0)
    private let isClosing = Atomic(false)

    init() {
        run("Witness") { [self] in
            var next = HostClock.now
            while !isClosing.load(ordering: .relaxed) {
                next += FrameTime.millisecond
                mach_wait_until(HostClock.ticks(at: next))
                let late = HostClock.now - next
                latest.max(late, ordering: .relaxed)
                if late > FrameTime.millisecond { next = HostClock.now }
            }
        }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }

    /// In milliseconds, since the last time somebody asked.
    func takeLatest() -> Double { Double(latest.exchange(0, ordering: .relaxed)) / 1e6 }
}
