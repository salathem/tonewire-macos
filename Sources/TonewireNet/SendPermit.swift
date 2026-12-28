// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization

/// The lock in front of everything that goes out. Only a `NetworkWatch` opens it, and it closes by itself.
///
/// **Without a watch nothing ever goes out.** If nobody hears a `StreamSender`, look at the status of the
/// watch first: in every new network somebody has to allow it.
///
/// Every packet asks here, on threads that must not wait. That is why it closes by itself after three
/// seconds, unless the watch says again and again that everything is as before: if the computer was asleep,
/// or this program was halted, it may be in another network when it goes on, and its first packets would be
/// faster than the watch.
public final class SendPermit: Sendable {
    enum Purpose: Int, Sendable {
        /// Streams and their announcements.
        case sound = 1
        /// Leading the clock of the network.
        case clock = 2
    }

    /// Allows something in one connection. If the cable comes into another network, it is worth nothing any
    /// more.
    struct Ticket: Sendable {
        let connection: Int
        private let purpose: Purpose
        private let permit: SendPermit

        fileprivate init(_ connection: Int, _ purpose: Purpose, _ permit: SendPermit) {
            (self.connection, self.purpose, self.permit) = (connection, purpose, permit)
        }

        /// Asked for every packet. Takes no lock and allocates no memory.
        var isValid: Bool { permit.isOpen(connection, purpose) }
    }

    /// In nanoseconds.
    private static let validFor = 3_000_000_000 as Int64
    /// If somebody does not want it any more, it may still fade out and say goodbye.
    private static let farewell = 500_000_000 as Int64

    /// The number of the connection, and in the lowest two bits what is allowed there.
    private let now = Atomic(0)
    private let soundUntil = Atomic<Int64>(0)
    private let clockUntil = Atomic<Int64>(0)
    private let longest = Atomic<Int64>(0)
    private let renewed = Atomic<Int64>(0)
    /// Also goes on while the computer sleeps. Only tests have another one.
    private let time: @Sendable () -> Int64

    init(time: @escaping @Sendable () -> Int64 = { HostClock.time(ofTicks: mach_continuous_time()) }) {
        self.time = time
    }

    // MARK: - Only for the watch

    /// Says what is true now. Call it several times per second, also if nothing has changed.
    func set(connection: Int, sound: Bool, clock: Bool) {
        let (time, old) = (noteTime(), now.load(ordering: .relaxed))
        let allowed = (sound ? Purpose.sound.rawValue : 0) | (clock ? Purpose.clock.rawValue : 0)
        // In this order: whoever sees that it is open for longer also sees for which connection.
        now.store(connection << 2 | allowed, ordering: .releasing)
        for purpose in [Purpose.sound, .clock] {
            if allowed & purpose.rawValue != 0 {
                store(time + Self.validFor, purpose)
            } else if old >> 2 != connection {
                store(0, purpose)
            } else if old & purpose.rawValue != 0 {
                store(time + Self.farewell, purpose)
            }
        }
    }

    /// Everything is as it was the last time. It only makes longer what is allowed.
    func renew() {
        let (time, now) = (noteTime(), now.load(ordering: .relaxed))
        for purpose in [Purpose.sound, .clock] where now & purpose.rawValue != 0 {
            store(time + Self.validFor, purpose)
        }
    }

    /// The time that also goes on while the computer sleeps.
    var timeNow: Int64 { time() }

    private func noteTime() -> Int64 {
        let time = time()
        let last = renewed.exchange(time, ordering: .relaxed)
        if last > 0 { longest.max(time - last, ordering: .relaxed) }
        return time
    }

    /// The watch is gone. Nobody knows anything any more.
    func close() { set(connection: (now.load(ordering: .relaxed) >> 2) + 1, sound: false, clock: false) }

    /// How long the watch was silent at most since somebody last asked, in nanoseconds. It must stay far
    /// below three seconds.
    func takeLongestPause() -> Int64 { longest.exchange(0, ordering: .relaxed) }

    private func store(_ time: Int64, _ purpose: Purpose) {
        switch purpose {
        case .sound: soundUntil.store(time, ordering: .releasing)
        case .clock: clockUntil.store(time, ordering: .releasing)
        }
    }

    // MARK: - For whoever sends

    /// `nil`: that is not allowed here. If the watch has only been silent for too long, there still is one,
    /// but it is not valid until the watch goes on.
    func ticket(for purpose: Purpose) -> Ticket? {
        let now = now.load(ordering: .acquiring)
        return now & purpose.rawValue != 0 ? Ticket(now >> 2, purpose, self) : nil
    }

    private func isOpen(_ connection: Int, _ purpose: Purpose) -> Bool {
        let until = purpose == .sound
            ? soundUntil.load(ordering: .acquiring) : clockUntil.load(ordering: .acquiring)
        return time() < until && now.load(ordering: .acquiring) >> 2 == connection
    }
}
