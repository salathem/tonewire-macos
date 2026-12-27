// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireCore

/// Where one thread writes down which clock counts, and any other thread reads it, also a real-time thread.
/// Reading takes no lock, waits for nobody and allocates no memory.
final class ClockBoard: Sendable {
    private static let size = 4

    private struct Place: ~Copyable {
        let timestamp = Atomic<UInt32>(0)
        let time = Atomic<Int64>(0)
        let frameDuration = Atomic(ClockEstimator.Clock.nominal)
        let name = Atomic(0)
    }

    // Data races: only one thread writes, and always into the oldest place. `written` hands it over. Whoever
    // reads looks again afterwards. Only if three more have come in the meantime, it could be a mixture.
    private let places = InlineArray<4, Place> { _ in Place() }
    private let written = Atomic(0)
    private let validUntil = Atomic<Int64>(.min)

    /// Only from the thread that listens. `name`: a number that stands for the name of the clock.
    func note(_ clock: ClockEstimator.Clock, name: Int, isValidUntil: Int64) {
        let count = written.load(ordering: .relaxed)
        // Whoever already sees something of the new one also sees how many there were before.
        atomicMemoryFence(ordering: .releasing)
        let place = count % Self.size
        places[place].timestamp.store(clock.timestamp, ordering: .relaxed)
        places[place].time.store(clock.time, ordering: .relaxed)
        places[place].frameDuration.store(clock.frameDuration, ordering: .relaxed)
        places[place].name.store(name, ordering: .relaxed)
        written.store(count + 1, ordering: .releasing)
        validUntil.store(isValidUntil, ordering: .releasing)
    }

    /// Nobody listens any more, so nothing is certain from now on.
    func expire() { validUntil.store(.min, ordering: .relaxed) }

    /// The last one, even if it is no longer valid. `nil`: there has never been any.
    func read() -> (clock: ClockEstimator.Clock, name: Int, isValidUntil: Int64)? {
        while true {
            let validUntil = validUntil.load(ordering: .acquiring)
            let count = written.load(ordering: .acquiring)
            guard count > 0 else { return nil }
            let place = (count - 1) % Self.size
            let clock = ClockEstimator.Clock(
                timestamp: places[place].timestamp.load(ordering: .relaxed),
                time: places[place].time.load(ordering: .relaxed),
                frameDuration: places[place].frameDuration.load(ordering: .relaxed))
            let name = places[place].name.load(ordering: .relaxed)
            atomicMemoryFence(ordering: .acquiring)
            if written.load(ordering: .relaxed) - count < Self.size - 1 { return (clock, name, validUntil) }
        }
    }
}
