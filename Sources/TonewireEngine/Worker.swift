// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// What an `Engine` does, one step after the other. It has no thread and no clock of its own, so tests can
/// let hours pass in a moment.
///
/// **It never gives up.** Every step looks at how everything is, not at what has happened. So it does not
/// matter if a message gets lost: whatever is missing is tried again, soon at first, then every few seconds,
/// for ever.
final class Worker {
    /// What it works with. Only tests have others.
    struct Parts: Sendable {
        var card: any SoundCard
        var openOutlet: @Sendable (_ interface: String) -> any StreamOutlet
        /// Whether sound really goes from the card to the sender at this time.
        var flows: @Sendable (CardToNetwork, Int64) -> Bool = { toNetwork, _ in toNetwork.status.isPlaying }
    }

    /// All that belongs to one setup. If anything in it changes, everything begins anew.
    final class Job {
        let setup: Setup
        let streams: [OwnStream]
        let toNetwork: CardToNetwork
        let meter: LevelMeter
        let outlet: any StreamOutlet

        init(_ setup: Setup, lastVersion: UInt64, _ parts: Parts) {
            self.setup = setup
            streams = setup.streams(lastVersion: lastVersion)
            // A setup that is not valid never comes here, and these numbers always work.
            toNetwork = CardToNetwork(rate: Double(FrameTime.rate), channels: setup.channels)!
            toNetwork.minimumDelay = Worker.minimumDelay
            for channel in 0..<setup.channels {
                toNetwork.connect(channel, to: NetworkChannel(card: channel)!)
            }
            meter = LevelMeter(toNetwork)
            outlet = parts.openOutlet(setup.interface)
            // At once, and whether there is sound or not: whoever listens at the other end should always find
            // them.
            for (slot, stream) in streams.enumerated() {
                outlet.begin(stream, from: toNetwork.source(for: slot)!)
            }
        }
    }

    /// Nobody plays an instrument to what comes out here. So a little more delay is worth fewer dropouts.
    static let minimumDelay = 10 * FrameTime.millisecond
    /// If the audio system does not load the driver for so long after a start, it will not do it by itself.
    static let driverPatience = 20 * FrameTime.second
    /// The card must bring a block at least that often.
    static let blockPatience = 2 * FrameTime.second
    /// A short disturbance that heals by itself is not worth an alarm.
    static let calmFor = 2 * FrameTime.second
    /// If the clock is often back at once, nobody notices anything, see `StreamSender`.
    static let clockPatience = 10 * FrameTime.second
    /// If something is stuck for so long that should heal by itself, everything begins anew.
    static let stuckPatience = 60 * FrameTime.second
    private static let lookAgainAfter = FrameTime.second
    private static let soundsFor = 2 * FrameTime.second
    /// About -70 dB. Below that nobody hears anything.
    private static let silence: Float = 0.0003
    /// So many attempts may fail before somebody is told.
    private static let harmlessFailures = 4

    private let parts: Parts
    private var card: any SoundCard { parts.card }
    /// The highest version that was ever announced, and who wants to know when it rises.
    private var lastVersion: UInt64
    private let remember: (UInt64) -> Void
    /// The card has the name of the setup now.
    private let named: (String) -> Void

    private(set) var job: Job?
    private var state = CardState(isInstalled: true, driver: nil, permission: .granted, isIntact: false)
    private var looked: Int64?
    private var hasAsked = false
    private var isOpen = false
    private var opening = Retry()
    private var openingFailure = CardFailure()
    private var configuring = Retry()
    private var blocks = 0
    private var lastBlock: Int64 = 0
    private var withoutDriverSince: Int64?
    private var lostClockSince: Int64?
    private var stuckSince: Int64?
    private var lastSound: Int64?
    private var asleep: Int64?
    /// The last light that was not orange, and when.
    private var lastGood: (light: Light, time: Int64)?

    init(
        _ parts: Parts, lastVersion: UInt64 = 0, remember: @escaping (UInt64) -> Void = { _ in },
        named: @escaping (String) -> Void = { _ in }
    ) {
        self.parts = parts
        self.lastVersion = lastVersion
        self.remember = remember
        self.named = named
    }

    /// - Parameters:
    ///   - now: On the `HostClock`.
    ///   - asleep: How long the computer has been asleep so far since it was switched on.
    ///   - setup: What should be. `nil`: nothing.
    ///   - mayRename: Somebody has just set it up, so the card may go away for a moment to get its name.
    ///   - hasNews: Something may have changed at the card.
    func step(
        at now: Int64, asleep: Int64 = 0, setup: Setup?, mayRename: Bool = false, hasNews: Bool = false
    ) -> Report {
        if setup != job?.setup { begin(setup) }
        if asleep - (self.asleep ?? asleep) > FrameTime.second { wakeUp(at: now) }
        self.asleep = asleep
        if hasNews {
            opening.hurry()
            configuring.hurry()
        }
        if hasNews || looked.map({ now - $0 >= Self.lookAgainAfter }) ?? true {
            looked = now
            state = card.look()
        }
        guard let job else {
            return describeCard(Report(light: .orange(.notSetUp)))
        }
        let cardReason = tendCard(job, mayRename, at: now)
        let statuses = job.outlet.status
        let all = job.streams.map { statuses[$0.id] }
        noteVersions(all)
        // The card first: without it nothing helps.
        let reasons = [cardReason] + all.map(Self.reason)
        let reason = reasons.compactMap(\.self).first { !$0.isWaiting } ?? reasons.compactMap(\.self).first
            ?? (parts.flows(job.toNetwork, now) ? nil : .preparing)
        renewIfStuck(job, all, reason, at: now)

        var report = describeCard(Report(light: light(all, reason, at: now), setup: job.setup))
        report.isSending = all.contains { $0?.state == .sending }
        if job.meter.takeHighest() > Self.silence { lastSound = now }
        report.isSounding = lastSound.map { now - $0 < Self.soundsFor } ?? false
        report.descriptions = all.compactMap { $0?.announcement?.sdp }
        return report
    }

    private func describeCard(_ report: Report) -> Report {
        var report = report
        report.hasCard = state.isInstalled
        report.cardName = state.driver?.name
        report.programs = state.programs
        return report
    }

    /// Returns at once. The goodbye takes a little longer, see `StreamSender`.
    func stop() {
        closeCard()
        job?.outlet.stop()
        job = nil
    }

    // MARK: - Beginning anew

    private func begin(_ setup: Setup?) {
        stop()
        (opening, configuring, hasAsked) = (Retry(), Retry(), false)
        (withoutDriverSince, lostClockSince, stuckSince, lastSound, lastGood) = (nil, nil, nil, nil, nil)
        looked = nil
        job = setup.map { Job($0, lastVersion: lastVersion, parts) }
    }

    /// Usually both the card and the network go on by themselves. If not, the usual patience is enough.
    private func wakeUp(at now: Int64) {
        job?.outlet.wakeUp()
        (lastBlock, looked) = (now, nil)
        opening.hurry()
    }

    /// Whatever can heal by itself has done so by then.
    private func renewIfStuck(_ job: Job, _ all: [SendingStatus?], _ reason: Reason?, at now: Int64) {
        let isStuck = switch reason {
        case .preparing: true
        case .network(.portTaken), .network(.system): true
        default: all.contains(nil)
        }
        guard isStuck else {
            stuckSince = nil
            return
        }
        guard let since = stuckSince else {
            stuckSince = now
            return
        }
        if now - since >= Self.stuckPatience { begin(job.setup) }
    }

    // MARK: - The card

    /// `nil`: it is open, and blocks come.
    private func tendCard(_ job: Job, _ mayRename: Bool, at now: Int64) -> Reason? {
        guard let driver = state.driver else {
            closeCard()
            let since = withoutDriverSince ?? now
            withoutDriverSince = since
            if !state.isInstalled { return .cardNotInstalled }
            return now - since < Self.driverPatience ? .preparing : .cardNotLoaded
        }
        withoutDriverSince = nil
        switch state.permission {
        case .granted: break
        case .denied:
            closeCard()
            return .microphoneDenied
        case .undecided:
            // As long as macOS asks, no call to the card would return.
            closeCard()
            if !hasAsked { card.askForPermission() }
            hasAsked = true
            return .microphoneQuestion
        }
        if let reason = configure(driver, job, mayRename, at: now) { return reason }
        return keepOpen(job, at: now)
    }

    /// `nil`: the card has the channels it should have.
    ///
    /// Its name is not worth waiting for. **With a new one the card goes away for a moment,** programs lose
    /// it, and macOS may take another one for its output. So that only happens when somebody has just set it
    /// up. A card with a wrong name works just as well.
    private func configure(
        _ driver: CardState.Driver, _ job: Job, _ mayRename: Bool, at now: Int64
    ) -> Reason? {
        let hasChannels = driver.channels == job.setup.channels
        let hasName = driver.name == job.setup.name
        if hasName, mayRename { named(job.setup.name) }
        // If the driver refuses the name, that must not go on for ever either.
        let renames = mayRename && !hasName && (!hasChannels || configuring.failures < Self.harmlessFailures)
        guard !hasChannels || renames else {
            if hasName || !mayRename { configuring.startOver() }
            return nil
        }
        if configuring.isDue(at: now) {
            if !hasChannels { closeCard() }
            card.configure(name: renames ? job.setup.name : nil, channels: job.setup.channels)
            configuring.failed(at: now)
            looked = nil
        }
        if hasChannels { return nil }
        return configuring.failures > Self.harmlessFailures ? .cardFails(0) : .preparing
    }

    private func keepOpen(_ job: Job, at now: Int64) -> Reason? {
        if isOpen {
            let new = card.blocks
            if new != blocks {
                // Whatever anybody says about the card: it works.
                (blocks, lastBlock) = (new, now)
                opening.startOver()
            } else if !state.isIntact {
                closeCard()
                opening.hurry()
            } else if now - lastBlock >= Self.blockPatience {
                closeCard()
                openingFailure = CardFailure()
                opening.failed(at: now)
            }
        }
        if !isOpen, opening.isDue(at: now) {
            do throws(CardFailure) {
                blocks = card.blocks
                try card.open(channels: job.setup.channels, into: job.toNetwork)
                (isOpen, lastBlock) = (true, now)
                state.isIntact = true
            } catch {
                openingFailure = error
                opening.failed(at: now)
            }
        }
        if isOpen, opening.failures == 0 { return nil }
        return opening.failures > Self.harmlessFailures ? .cardFails(openingFailure.number) : .preparing
    }

    private func closeCard() {
        if isOpen { card.close() }
        isOpen = false
    }

    // MARK: - The network

    /// `nil`: this stream goes out.
    private static func reason(_ status: SendingStatus?) -> Reason? {
        switch status?.state {
        case nil: .preparing
        case .listening: .checkingAddress
        case .sending: nil
        case .taken(let other): .addressTaken(by: other)
        case .targetNotAllowed: .addressNotAllowed
        case .problem(let problem): .network(problem)
        }
    }

    private func noteVersions(_ all: [SendingStatus?]) {
        let highest = all.compactMap { $0?.announcement?.version }.max() ?? 0
        guard highest > lastVersion else { return }
        lastVersion = highest
        remember(highest)
    }

    private func light(_ all: [SendingStatus?], _ reason: Reason?, at now: Int64) -> Light {
        let paces = all.map { $0?.pace }
        let isLost = paces.contains { if case .networkLost = $0 { true } else { false } }
        lostClockSince = isLost ? lostClockSince ?? now : nil
        if let reason {
            // Nobody can do anything about it, and it is probably over at once.
            if reason == .preparing, let lastGood, now - lastGood.time < Self.calmFor {
                return lastGood.light
            }
            return .orange(reason)
        }
        let isInTime = paces.allSatisfy { pace in
            switch pace {
            case .network: true
            case .networkLost: now - (lostClockSince ?? now) < Self.clockPatience
            case .own, nil: false
            }
        }
        lastGood = (isInTime ? .green : .yellow, now)
        return isInTime ? .green : .yellow
    }
}
