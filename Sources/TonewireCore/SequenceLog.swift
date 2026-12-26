// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Keeps track of sequence numbers: what is missing, what comes twice, what comes late.
struct SequenceLog {
    enum Finding {
        case new
        /// Was counted as missing and has now arrived after all.
        case late
        /// Was here before, or is too old to tell.
        case stale
    }

    /// How far back it remembers what has arrived.
    private static let memory = 1024
    private var seen = InlineArray<16, UInt64>(repeating: 0)
    private var highest = 0
    private var first = 0
    private(set) var missing = 0

    /// Forgets what came before. What was already counted as missing stays counted.
    mutating func start(at number: UInt16) {
        for i in seen.indices { seen[i] = 0 }
        // Far enough above zero that older numbers are still valid indices.
        highest = 1 << 16 | Int(number)
        first = highest
        mark(highest)
    }

    /// How far this number is ahead of the highest one so far.
    func distance(to number: UInt16) -> Int {
        Int(Int16(bitPattern: number &- UInt16(truncatingIfNeeded: highest)))
    }

    mutating func take(_ number: UInt16) -> Finding {
        let distance = distance(to: number)
        let full = highest + distance
        if distance > 0 {
            // The memory is a ring: skipped places still hold marks from an earlier round.
            for i in max(highest + 1, full - Self.memory + 1)..<full {
                seen[(i >> 6) & 15] &= ~(1 << UInt64(i & 63))
            }
            missing += distance - 1
            highest = full
            mark(full)
            return .new
        }
        guard full >= first, distance > -Self.memory, !isMarked(full) else { return .stale }
        missing -= 1
        mark(full)
        return .late
    }

    private func isMarked(_ number: Int) -> Bool {
        seen[(number >> 6) & 15] & 1 << UInt64(number & 63) != 0
    }

    private mutating func mark(_ number: Int) {
        seen[(number >> 6) & 15] |= 1 << UInt64(number & 63)
    }
}
