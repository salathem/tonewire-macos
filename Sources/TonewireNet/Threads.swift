// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// The kernel's name for this task is a global variable, and the compiler does not know that it never changes.
@preconcurrency import Darwin

/// Wakes a thread that waits. Neither allocates nor waits, so a real-time thread may call it.
final class Waker: Sendable {
    private let semaphore: semaphore_t

    init() {
        var new = semaphore_t()
        semaphore_create(mach_task_self_, &new, SYNC_POLICY_FIFO, 0)
        semaphore = new
    }

    deinit { semaphore_destroy(mach_task_self_, semaphore) }

    func wake() { semaphore_signal(semaphore) }

    func wait(atMost milliseconds: Int) {
        let (seconds, rest) = milliseconds.quotientAndRemainder(dividingBy: 1000)
        let limit = mach_timespec_t(tv_sec: UInt32(seconds), tv_nsec: Int32(rest * 1_000_000))
        semaphore_timedwait(semaphore, limit)
    }
}

/// Runs something on a thread of its own. The result is the number of the error, or 0: the system does not
/// always have a thread to give.
package func startThread(
    _ name: StaticString, isRealTime: Bool = false, _ work: @escaping @Sendable () -> Void
) -> Int32 {
    final class Task: Sendable {
        let name: StaticString
        let isRealTime: Bool
        let work: @Sendable () -> Void
        init(_ name: StaticString, _ isRealTime: Bool, _ work: @escaping @Sendable () -> Void) {
            (self.name, self.isRealTime, self.work) = (name, isRealTime, work)
        }
    }
    var attributes = pthread_attr_t()
    var thread: pthread_t?
    pthread_attr_init(&attributes)
    defer { pthread_attr_destroy(&attributes) }
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED)
    // With a lower priority macOS stretches every short pause up to 170 ms.
    let priority = isRealTime ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED
    pthread_attr_set_qos_class_np(&attributes, priority, 0)
    let task = Unmanaged.passRetained(Task(name, isRealTime, work))
    let error = pthread_create(&thread, &attributes, { task in
        let task = Unmanaged<Task>.fromOpaque(task).takeRetainedValue()
        task.name.withUTF8Buffer {
            _ = pthread_setname_np(UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self))
        }
        if task.isRealTime { becomeRealTime() }
        task.work()
        return nil
    }, task.toOpaque())
    if error != 0 { task.release() }
    return error
}

/// Gives the running thread the priority of an audio program: every millisecond at most 0.25 ms of work,
/// done after 0.5 ms at the latest.
private func becomeRealTime() {
    var policy = thread_time_constraint_policy_data_t(
        period: UInt32(HostClock.ticks(at: 1_000_000)), computation: UInt32(HostClock.ticks(at: 250_000)),
        constraint: UInt32(HostClock.ticks(at: 500_000)), preemptible: 1)
    let count = MemoryLayout.size(ofValue: policy) / MemoryLayout<integer_t>.size
    // It also works without the priority, only sometimes too late when the computer is busy.
    _ = withUnsafeMutablePointer(to: &policy) {
        $0.withMemoryRebound(to: integer_t.self, capacity: count) {
            thread_policy_set(
                pthread_mach_thread_np(pthread_self()), thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0,
                mach_msg_type_number_t(count))
        }
    }
}
