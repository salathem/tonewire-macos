// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Decides what to begin anew if something should work and does not. It only calculates, so every situation
/// can be tried without a network and without a card.
///
/// Everything in this program already keeps trying by itself. This is for whatever nobody has thought of.
/// - **The mildest step first:** the part itself, and then the whole engine.
/// - **It never disturbs what works.** As long as sound goes out or comes in, only the broken part begins
///   anew.
/// - **Never in a circle.** The pauses grow up to ten minutes. The program itself never begins anew.
/// - **Never where somebody has to decide.** Such a part is `resting`.
struct Healer: Sendable {
    enum Part: Int, CaseIterable, Sendable {
        /// Knowing in which network we are.
        case network
        case card
        case sending
        case clock
        case receiving
    }

    enum Condition: Equatable, Sendable {
        case fine
        /// Nobody wants it, or somebody has to do something first, or the cable is out.
        case resting
        /// It should work, and does not. For so long that is usual, in nanoseconds.
        case missing(patience: Int64)

        var isMissing: Bool { if case .missing = self { true } else { false } }
    }

    /// Something has appeared that may help.
    enum Mark: Hashable, Sendable {
        case address(UInt32), network(String), clock, card, program
        /// The computer has slept for so long in all.
        case awake(Int64)
    }

    struct Situation: Equatable, Sendable {
        var parts: [Part: Condition] = [:]
        /// Sound goes from the card into the network, be it silence, or from the network to the card.
        var isUseful = false
        var marks: Set<Mark> = []
    }

    enum Step: Equatable, Sendable {
        case reopen(Part)
        case restartEngine(Part)
    }

    enum State: Equatable, Sendable {
        case calm
        /// It has begun something anew, and that does not work yet.
        case reconnecting
        /// Nothing has helped. It goes on trying, but seldom, and somebody should know.
        case gaveUp
    }

    private enum Level { case part, engine }

    private struct Case {
        /// Since when it is missing. `nil`: it is not.
        var since: Int64?
        /// Since when it is not. Only after `trust` everything is forgotten.
        var goodSince: Int64?
        var attempts = 0
        var last = Int64.min / 2
        var next = Int64.min
        /// Something has appeared, so the mildest step comes at once.
        var isHurried = false
    }

    /// Between the steps.
    static let pauses = [30, 120, 600].map { $0 * FrameTime.second }
    /// The same part never begins anew faster than that, whatever appears.
    static let shortest = 10 * FrameTime.second
    /// What has appeared needs a moment itself.
    private static let hurry = 2 * FrameTime.second
    /// After so long without trouble it counts as healed.
    private static let trust = 60 * FrameTime.second

    private(set) var state = State.calm
    private var cases: [Part: Case] = [:]
    private var marks: Set<Mark> = []

    /// Call it about once per second. `nil`: there is nothing to do.
    ///
    /// Never more than one step at a time: perhaps it also heals the others.
    mutating func step(_ now: Situation, at time: Int64) -> Step? {
        let hasNews = !now.marks.subtracting(marks).isEmpty
        marks = now.marks
        for part in Part.allCases { note(part, now.parts[part] ?? .resting, hasNews, at: time) }
        var step: Step?
        for part in Part.allCases {
            step = take(part, now, at: time)
            if step != nil { break }
        }
        state = describe(at: time)
        return step
    }

    private mutating func note(_ part: Part, _ condition: Condition, _ hasNews: Bool, at time: Int64) {
        var one = cases[part] ?? Case()
        defer { cases[part] = one }
        guard case .missing(let patience) = condition else {
            one.goodSince = one.goodSince ?? time
            (one.since, one.isHurried) = (nil, false)
            if let good = one.goodSince, time - good >= Self.trust { one = Case(goodSince: good) }
            return
        }
        one.goodSince = nil
        let since = one.since ?? time
        one.since = since
        // Whoever is still in time needs no help.
        guard one.attempts > 0 else { return one.next = max(one.next, since + patience) }
        guard hasNews else { return }
        one.isHurried = true
        // What was begun anew must get the time it usually takes, however often something appears.
        one.next = min(one.next, max(time + Self.hurry, one.last + max(Self.shortest, patience)))
    }

    private mutating func take(_ part: Part, _ now: Situation, at time: Int64) -> Step? {
        guard var one = cases[part], one.since != nil, time >= one.next else { return nil }
        defer { cases[part] = one }
        // Sound goes on without the clock of the network, so nothing else ever has to stop for it.
        let isMild = one.isHurried || one.attempts == 0 || now.isUseful || part == .clock
        let level = isMild ? Level.part : .engine
        if !one.isHurried { one.attempts += 1 }
        one.isHurried = false
        one.last = time
        one.next = time + Self.pauses[min(max(one.attempts, 1), Self.pauses.count) - 1]
        switch level {
        case .part: return .reopen(part)
        case .engine:
            // Everything begins anew, so all others get their time too.
            postpone(all: part, to: time + Self.pauses[0])
            return .restartEngine(part)
        }
    }

    private mutating func postpone(all but: Part, to time: Int64) {
        for part in Part.allCases where part != but {
            let next = cases[part]?.next ?? time
            cases[part]?.next = max(next, time)
        }
    }

    /// Only about what goes out, or what everything depends on: the others say for themselves how they are.
    private func describe(at time: Int64) -> State {
        let ill = [Part.network, .card, .sending].compactMap { cases[$0] }.filter {
            $0.since != nil && $0.attempts > 0
        }
        // The engine has begun anew too, and has had its time.
        if ill.contains(where: { $0.attempts > 1 && time - $0.last >= Self.trust }) { return .gaveUp }
        // It stays with that until it works, also while it tries once more.
        if ill.contains(where: { $0.attempts > 2 }) { return .gaveUp }
        return ill.isEmpty ? .calm : .reconnecting
    }
}
