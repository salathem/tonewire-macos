// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Darwin
import Synchronization
import TonewireAudio

/// A sound card that does not exist, with everything that can happen to a real one. For tests and for
/// `--demo`.
public final class PretendedCard: SoundCard {
    struct Content {
        var isInstalled = true
        /// The audio system shows it.
        var isLoaded = true
        var permission = CardState.Permission.granted
        /// What the user will answer. `nil`: nothing yet.
        var answer: CardState.Permission? = .granted
        var driver = CardState.Driver(name: "Tonewire", channels: 2)
        /// It only does what it is asked the next time but so many.
        var refusals = 0
        /// Opening fails with this number.
        var failure: Int32?
        /// Core Audio says so, but it is not true.
        var seemsBroken = false
        /// It opens, but gives nothing.
        var isMute = false
        var programs: [Program] = []

        var toNetwork: CardToNetwork?
        var openedChannels = 0
        var isBroken = false
        var changed: @Sendable () -> Void = {}

        // What a test wants to know.
        var openings = 0
        var questions = 0
        var configurations = 0
        /// How often it got another name. Each time a real card goes away for a moment.
        var names = 0
        /// Somebody has opened it although it was open, or not allowed, or with other channels.
        var mistakes = 0
        /// Whoever looks waits until this is over.
        var hangs = false
    }

    private let content = Mutex(Content())
    private let count = Atomic(0)

    public init() {}

    func change<T: Sendable>(_ change: (inout Content) -> T) -> T { content.withLock { change(&$0) } }
    var now: Content { content.withLock(\.self) }
    var isOpen: Bool { content.withLock { $0.toNetwork != nil } }
    /// Core Audio says that something has changed.
    func tell() { content.withLock(\.changed)() }

    /// Like when somebody restarts the audio system: everything that was open is worth nothing any more.
    func restart() {
        change { content in
            content.isBroken = true
            content.isLoaded = false
        }
    }

    // MARK: - SoundCard

    public var blocks: Int { count.load(ordering: .relaxed) }
    public func watch(_ changed: @escaping @Sendable () -> Void) { change { $0.changed = changed } }

    public func look() -> CardState {
        while content.withLock(\.hangs) { usleep(5000) }
        return change { content in
            CardState(
                isInstalled: content.isInstalled, driver: content.isLoaded ? content.driver : nil,
                permission: content.permission,
                isIntact: content.toNetwork != nil && !content.isBroken && !content.seemsBroken
                    && content.isLoaded
                    && content.openedChannels == content.driver.channels,
                programs: content.isLoaded ? content.programs : [])
        }
    }

    public func configure(name: String?, channels: Int) {
        change { content in
            content.configurations += 1
            guard content.isLoaded else { return }
            if content.refusals > 0 { content.refusals -= 1 } else {
                if let name, name != content.driver.name { content.names += 1 }
                content.driver = CardState.Driver(name: name ?? content.driver.name, channels: channels)
            }
        }
    }

    public func askForPermission() {
        change { content in
            content.questions += 1
            if let answer = content.answer { content.permission = answer }
        }
    }

    public func open(channels: Int, into toNetwork: CardToNetwork) throws(CardFailure) {
        let failure = change { content -> CardFailure? in
            content.openings += 1
            guard content.isLoaded else { return CardFailure(1) }
            if let failure = content.failure { return CardFailure(failure) }
            if content.toNetwork != nil || content.permission != .granted
                || content.driver.channels != channels
                || toNetwork.channels != channels
            {
                content.mistakes += 1
            }
            (content.toNetwork, content.openedChannels, content.isBroken) = (toNetwork, channels, false)
            return nil
        }
        if let failure { throw failure }
    }

    public func close() { change { $0.toNetwork = nil } }

    // MARK: - The sound

    /// One block, if somebody has opened it. Like the real-time thread of a real card.
    func give(_ block: (CardToNetwork) -> Void) {
        let toNetwork = content.withLock { content in
            content.isBroken || content.isMute || !content.isLoaded ? nil : content.toNetwork
        }
        guard let toNetwork else { return }
        block(toNetwork)
        count.add(1, ordering: .relaxed)
    }

    /// The first channels of a longer list, one frame after the other.
    public func give(_ samples: UnsafeBufferPointer<Float>, frames: Int, stride: Int) {
        guard let first = samples.baseAddress else { return }
        give { toNetwork in
            toNetwork.take(frames: frames, at: 0) { $0 < stride ? (first + $0, stride) : nil }
        }
    }

    /// Only says that a block came, for tests that need no sound.
    func giveNothing() { give { _ in } }
}
#endif
