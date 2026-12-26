// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization

/// Lets only one in at a time. Whoever does not get in goes on and does not wait.
///
/// Usually there is only one anyway. But if another thread takes over, it sees everything the one before it did,
/// and the two are never inside together.
struct Gate: ~Copyable, Sendable {
    private let isTaken = Atomic(false)

    func enter() -> Bool {
        isTaken.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged
    }
    func leave() { isTaken.store(false, ordering: .releasing) }
}

/// Between silent and open. It begins and ends gently and never jumps, not even if it turns around halfway.
struct Fade: BitwiseCopyable {
    private(set) var step = 0

    var isClosed: Bool { step == 0 }

    static func open(after steps: Int) -> Fade { Fade(step: steps) }
    func isOpen(after steps: Int) -> Bool { step >= steps }

    /// Goes one frame further, and says how much of the sound is heard. The whole way takes `steps` frames.
    mutating func move(up: Bool, of steps: Int) -> Float {
        step = up ? min(steps, step + 1) : max(0, step - 1)
        let x = Float(step) / Float(steps)
        return x * x * (3 - 2 * x)
    }
}

/// Which channel of one side goes to which one of the other side. Any thread may change that at any time.
struct Patch: ~Copyable, Sendable {
    static let limit = 128
    static let nothing = -1

    // Every output changes on its own, so the order in which others see that does not matter.
    private let sources = InlineArray<128, Atomic<Int>> { _ in Atomic(Patch.nothing) }

    func connect(_ source: Int?, to output: Int) {
        guard (0..<Self.limit).contains(output) else { return }
        sources[output].store(source ?? Self.nothing, ordering: .relaxed)
    }

    /// `nothing`: this output is silent.
    func source(of output: Int) -> Int {
        (0..<Self.limit).contains(output) ? sources[output].load(ordering: .relaxed) : Self.nothing
    }
}

/// From one time to the other in seconds, also backwards. Never crashes, whatever anybody calls a time.
func seconds(from: Int64, to: Int64) -> Double { Double(to &- from) / 1e9 }
