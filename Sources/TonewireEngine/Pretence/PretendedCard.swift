// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Darwin
import Synchronization
import TonewireAudio
import TonewireCore

/// A sound card that does not exist, with everything that can happen to a real one. For tests and for
/// `--demo`.
public final class PretendedCard: SoundCard {
    struct Content {
        var isInstalled = true
        /// The audio system shows it.
        var isLoaded = true
        var permission = CardState.Permission.granted
        var way = SoundWay.microphone(.olderCard)
        /// What the user will answer. `nil`: nothing yet.
        var answer: CardState.Permission? = .granted
        var driver = CardState.Driver(name: "Tonewire", channels: 2, version: 1)
        /// It only does what it is asked the next time but so many.
        var refusals = 0
        /// Opening fails with this number.
        var failure: Int32?
        /// Core Audio says so, but it is not true.
        var seemsBroken = false
        /// It opens, but gives and takes nothing.
        var isMute = false
        var programs: [Program] = []
        /// `nil`: the driver is too old to say so.
        var clock: CardSteering.Point?

        var toNetwork: CardToNetwork?
        var fromNetwork: StreamInputs?
        var openedChannels: [CardSide: Int] = [:]
        /// So many were asked for at once.
        var frames: [CardSide: Int] = [:]
        /// These are worth nothing any more, although nobody has closed them.
        var broken: Set<CardSide> = []
        var changed: @Sendable () -> Void = {}

        // What a test wants to know.
        /// How somebody wants to lead the clock.
        var leads: [Double] = []
        var clockQuestions = 0
        var openings = 0
        /// Only of the inputs.
        var inputOpenings = 0
        var questions = 0
        var configurations = 0
        /// How often it got another name. Each time a real card goes away for a moment.
        var names = 0
        /// Somebody has opened a side although it was open, or not allowed, or with other channels.
        var mistakes = 0
        /// Whoever looks waits until this is over.
        var hangs = false

        /// Everything that was open is worth nothing any more.
        mutating func breakAll() { broken = Set(CardSide.allCases) }
        /// Like when somebody restarts the audio system.
        mutating func restart() {
            breakAll()
            isLoaded = false
        }
        func works(_ side: CardSide) -> Bool {
            isLoaded && !isMute && !broken.contains(side) && openedChannels[side] == driver.channels
        }
    }

    private let content = Mutex(Content())
    private let toNetwork = BlockCounter()
    private let fromNetwork = BlockCounter()

    public init() {}

    func change<T: Sendable>(_ change: (inout Content) -> T) -> T { content.withLock { change(&$0) } }
    var now: Content { content.withLock(\.self) }
    /// So many frames a program should give or take at once. For the thread of a card, so without a copy of
    /// everything.
    var blockSize: Int { content.withLock { $0.frames[.toNetwork] ?? $0.frames[.fromNetwork] ?? 256 } }
    var isOpen: Bool { content.withLock { $0.toNetwork != nil } }
    var hasOpenInputs: Bool { content.withLock { $0.fromNetwork != nil } }
    /// Core Audio says that something has changed.
    func tell() { content.withLock(\.changed)() }

    func restart() { change { $0.restart() } }

    // MARK: - SoundCard

    public func blocks(_ side: CardSide) -> Int { (side == .toNetwork ? toNetwork : fromNetwork).value }
    public func watch(_ changed: @escaping @Sendable () -> Void) { change { $0.changed = changed } }

    public func look() -> CardState {
        while content.withLock(\.hangs) { usleep(5000) }
        return change { content in
            CardState(
                isInstalled: content.isInstalled, driver: content.isLoaded ? content.driver : nil,
                permission: content.permission, way: content.way,
                intact: content.seemsBroken
                    ? [] : Set(CardSide.allCases.filter { side in
                        content.isLoaded && !content.broken.contains(side)
                            && content.openedChannels[side] == content.driver.channels
                    }),
                programs: content.isLoaded ? content.programs : [])
        }
    }

    public func configure(name: String?, channels: Int) {
        change { content in
            content.configurations += 1
            guard content.isLoaded else { return }
            if content.refusals > 0 { content.refusals -= 1 } else {
                if let name, name != content.driver.name { content.names += 1 }
                content.driver.name = name ?? content.driver.name
                content.driver.channels = channels
            }
        }
    }

    public func askForPermission() {
        change { content in
            content.questions += 1
            if let answer = content.answer { content.permission = answer }
        }
    }

    public func open(channels: Int, frames: Int, into toNetwork: CardToNetwork) throws(CardFailure) {
        try open(.toNetwork, channels, frames, toNetwork.channels) { content in
            content.openings += 1
            // Without permission macOS would ask the user now, and nothing would go on until he answers.
            if content.permission != .granted, content.way != .shared { content.mistakes += 1 }
        } then: { $0.toNetwork = toNetwork }
    }

    public func open(
        channels: Int, frames: Int, from fromNetwork: StreamInputs
    ) throws(CardFailure) {
        try open(.fromNetwork, channels, frames, fromNetwork.channels) { $0.inputOpenings += 1 } then: {
            $0.fromNetwork = fromNetwork
        }
    }

    private func open(
        _ side: CardSide, _ channels: Int, _ frames: Int, _ theirs: Int, _ count: (inout Content) -> Void,
        then finish: (inout Content) -> Void
    ) throws(CardFailure) {
        let failure = change { content -> CardFailure? in
            count(&content)
            guard content.isLoaded else { return CardFailure(1) }
            if let failure = content.failure { return CardFailure(failure) }
            if content.openedChannels[side] != nil || content.driver.channels != channels
                || theirs != channels
            {
                content.mistakes += 1
            }
            content.openedChannels[side] = channels
            content.frames[side] = frames
            content.broken.remove(side)
            finish(&content)
            return nil
        }
        if let failure { throw failure }
    }

    public func close(_ side: CardSide) {
        change { content in
            content.openedChannels[side] = nil
            if side == .toNetwork { content.toNetwork = nil } else { content.fromNetwork = nil }
        }
    }

    public func clock() -> CardSteering.Point? {
        change { content in
            content.clockQuestions += 1
            return content.clock
        }
    }

    public func lead(_ millionths: Double) { change { $0.leads.append(millionths) } }

    // MARK: - The sound

    /// One block that programs have played, if somebody has opened that side. Like the real-time thread of a
    /// real card.
    func give(_ block: (CardToNetwork) -> Void) {
        guard let open = content.withLock({ $0.works(.toNetwork) ? $0.toNetwork : nil }) else { return }
        block(open)
        toNetwork.add()
    }

    /// One block for programs that record.
    func fill(_ block: (StreamInputs) -> Void) {
        guard let open = content.withLock({ $0.works(.fromNetwork) ? $0.fromNetwork : nil }) else { return }
        block(open)
        fromNetwork.add()
    }

    /// The first channels of a longer list, one frame after the other.
    public func give(_ samples: UnsafeBufferPointer<Float>, frames: Int, stride: Int) {
        guard let first = samples.baseAddress else { return }
        give { toNetwork in
            toNetwork.take(frames: frames, at: 0) { $0 < stride ? (first + $0, stride) : nil }
        }
    }

    /// Only says that a program records.
    public func takeNothing() { fill { _ in } }

    /// Only says that blocks went through, for tests that need no sound.
    public func giveNothing() {
        give { _ in }
        fill { _ in }
    }
}
#endif
