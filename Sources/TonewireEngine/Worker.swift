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
///
/// What goes out and what comes in share the card and its driver, and nothing else. If one of them begins
/// anew, the other one plays on.
final class Worker {
    /// What it works with. Only tests have others.
    struct Parts: Sendable {
        var card: any SoundCard
        var openOutlet: @Sendable (_ interface: String) -> any StreamOutlet
        var openInlet: @Sendable (_ interface: String, _ fromNetwork: StreamInputs) -> any StreamInlet
        var openSearch: @Sendable (_ interface: String) -> any StreamSearch
        /// Whether sound really goes from the card to the sender at this time.
        var flows: @Sendable (CardToNetwork, Int64) -> Bool = { toNetwork, _ in toNetwork.status.isPlaying }
        /// What is shown as the delay of a stream, in nanoseconds: what was measured, not what somebody
        /// wants. Where no sound really flows, nothing can be measured.
        var delay: @Sendable (_ measured: Int64?, _ wanted: Int64) -> Int64? = { measured, _ in measured }
        /// The oldest driver that has everything we need.
        var neededDriver = 1
        var desk: any EngineDesk = NoDesk()
        /// Lets somebody listen to what goes out.
        var tap: @Sendable (_ source: any BlockSource, _ slot: Int) -> any BlockSource = { source, _ in
            source
        }
    }

    /// What somebody wants.
    struct Wish {
        /// `nil`: nothing at all.
        var setup: Setup?
        var incoming = Incoming()
        /// Somebody has just set it up, so the card may go away for a moment to get its name.
        var mayRename = false
    }

    /// Who wants to know what the worker finds out.
    struct Listeners {
        /// The highest version that was ever announced.
        var announced: (UInt64) -> Void = { _ in }
        /// The card has this name now.
        var named: (String) -> Void = { _ in }
        /// The devices describe these streams in another way now.
        var followed: (_ old: IncomingStream, _ new: IncomingStream) -> Void = { _, _ in }
    }

    /// If the audio system does not load the driver for so long after a start, it will not do it by itself.
    static let driverPatience = 20 * FrameTime.second
    /// A short disturbance that heals by itself is not worth an alarm.
    static let calmFor = 2 * FrameTime.second
    /// If the clock is often back at once, nobody notices anything, see `StreamSender`.
    static let clockPatience = 10 * FrameTime.second
    /// If something is stuck for so long that should heal by itself, it begins anew.
    static let stuckPatience = 60 * FrameTime.second
    private static let lookAgainAfter = FrameTime.second
    private static let steersEvery = FrameTime.second
    /// The first one whose clock can be led.
    private static let driverWithClock = 2
    private static let soundsFor = 2 * FrameTime.second
    /// About -70 dB. Below that nobody hears anything.
    private static let silence: Float = 0.0003

    private let parts: Parts
    private var card: any SoundCard { parts.card }
    private var lastVersion: UInt64
    private let listeners: Listeners

    private(set) var setup: Setup?
    /// `nil`: it should only listen.
    private(set) var sending: Sending?
    private(set) var listening: Listening?

    private var state = CardState(isInstalled: true, driver: nil, permission: .granted)
    private var looked: Int64?
    private var toNetwork = CardLine(.toNetwork)
    private var fromNetwork = CardLine(.fromNetwork)
    /// So many the card should give and take at once.
    private var frames = 0
    private var hasAsked = false
    private var configuring = Retry()
    private var withoutDriverSince: Int64?
    private var lostClockSince: Int64?
    private var stuckSince: Int64?
    private var lastSound: Int64?
    private var asleep: Int64?
    private var steering = CardSteering()
    private var steered: Int64?
    private var isLeading = false
    /// Somebody has said that nothing should go out in this network.
    private var isRefused = false
    /// The last light that was not orange, and when.
    private var lastGood: (light: Light, time: Int64)?
    /// How everything is, for the `Healer`.
    private(set) var situation = Healer.Situation()
    /// How many packets of our own streams have gone out, and when there was the last new one.
    private var packets: (count: Int, time: Int64)?
    /// Our streams go out, but nobody can find them.
    private(set) var cannotAnnounce = false
    /// From the moment a program plays something until it leaves, in nanoseconds.
    var delay: Int64? { sending?.delay }
    /// How often sound was missing while it went from the card into the network.
    var dropouts: Int { sending?.toNetwork.status.dropouts ?? 0 }

    init(_ parts: Parts, lastVersion: UInt64 = 0, _ listeners: Listeners = Listeners()) {
        self.parts = parts
        self.lastVersion = lastVersion
        self.listeners = listeners
    }

    /// - Parameters:
    ///   - now: On the `HostClock`.
    ///   - asleep: How long the computer has been asleep so far since it was switched on.
    ///   - hasNews: Something may have changed at the card.
    func step(at now: Int64, asleep: Int64 = 0, _ wish: Wish, hasNews: Bool = false) -> Report {
        if wish.setup != setup { begin(wish.setup, wish.incoming) }
        if let setup, let listening {
            adjustCard(setup, wish.incoming)
            listening.listen(to: wish.incoming, setup, frames: frames, at: now)
        }
        if asleep - (self.asleep ?? asleep) > FrameTime.second { wakeUp(at: now) }
        self.asleep = asleep
        parts.desk.work(at: now)
        if hasNews {
            toNetwork.hurry()
            fromNetwork.hurry()
            configuring.hurry()
        }
        let looks = hasNews || opensNow(at: now) || looked.map { now - $0 >= Self.lookAgainAfter } ?? true
        if looks {
            looked = now
            state = card.look()
        }
        guard let setup, let listening else {
            situation = Healer.Situation()
            return describeCard(Report(light: .orange(.notSetUp)))
        }

        let reason = prepareCard(setup, wish.mayRename, at: now)
        var report = describeCard(Report(light: .green, setup: setup))
        (report.place, report.lacksAddress) = (parts.desk.place, parts.desk.lacksAddress(at: now))
        let inputs = playIncoming(listening, reason, at: now)
        report.incoming = listening.reports(card: inputs, at: now).map { Self.withAddress($0, report) }
        if looks { listening.follow(at: now, listeners.followed) }
        isRefused = if case .refused? = report.place { true } else { false }
        var parts: [Healer.Part: Healer.Condition] = [
            .clock: clock(at: now), .receiving: listening.condition(report.incoming, at: now),
        ]
        let outputs = sending.flatMap { isRefused ? nil : reason ?? takeSound($0, at: now) }
        parts[.card] = condition(ofCard: outputs, inputs, report)
        if let sending, !isRefused {
            parts[.sending] = send(sending, setup, outputs, &report, at: now)
        } else {
            // Nobody wants the sound, so nobody takes it.
            toNetwork.close(card)
            report.light = sending != nil && report.incoming.isEmpty
                ? .off : light(first([reason] + Self.reasons(report.incoming)), .green, at: now)
        }
        parts[.network] = network(setup, report)
        let goesOut = parts[.sending] == .fine && outputs == nil
        situation = Healer.Situation(
            parts: parts, isUseful: goesOut || report.incoming.contains { $0.state.isFine || $0.state.isPlaying },
            marks: marks(report, asleep))
        report.isCardLed = lead(at: now)
        if report.isCardOutdated, case .orange(.cardFails) = report.light {
            report.light = .orange(.cardOutdated)
        }
        return report
    }

    /// What it saw a second ago is not good enough for that: the card may have other channels by now, or the
    /// microphone may be forbidden.
    private func opensNow(at now: Int64) -> Bool {
        guard state.driver != nil else { return false }
        return sending != nil && !isRefused && state.mayTakeSound && toNetwork.opensNow(at: now)
            || listening?.isNeeded == true && fromNetwork.opensNow(at: now)
    }

    private func describeCard(_ report: Report) -> Report {
        var report = report
        report.hasCard = state.isInstalled
        (report.cardName, report.cardVersion) = (state.driver?.name, state.driver?.version)
        report.way = state.driver.map { _ in state.way }
        report.isCardOutdated = state.driver?.version.map { $0 < parts.neededDriver } ?? false
        report.programs = state.programs
        return report
    }

    /// Returns at once. The goodbye takes a little longer, see `StreamSender`.
    func stop() {
        closeCard()
        sending?.outlet.stop()
        listening?.stop()
        (sending, listening, setup) = (nil, nil, nil)
        parts.desk.use(nil)
    }

    // MARK: - Beginning anew

    private func begin(_ new: Setup?, _ incoming: Incoming) {
        let restart = Restart(from: setup, to: new, incoming)
        guard let new, restart.contains(.sending) else {
            // Only the delay is another one. The streams go on, and nobody has to listen for twelve seconds.
            setup = new
            if let new { sending?.setDelay(new.sendDelay) } else { stop() }
            return
        }
        // In this order: whoever does not want to send any more should not be asked for it either.
        parts.desk.wantToSend(new.sends)
        if new.interface != setup?.interface { parts.desk.use(new.interface) }
        // What comes in can play on if neither the card nor the cable is another one.
        if new.channels != setup?.channels { closeCard() }
        if restart.contains(.receiving) {
            fromNetwork.close(card)
            listening?.stop()
            listening = Listening(new, parts)
        }
        setup = new
        (hasAsked, looked, withoutDriverSince, lastSound) = (false, nil, nil, nil)
        configuring.startOver()
        beginSending()
    }

    /// With other blocks both sides have to be opened anew. That is a pause of a moment.
    private func adjustCard(_ setup: Setup, _ incoming: Incoming) {
        let new = setup.cardFrames(incoming)
        guard new != frames else { return }
        frames = new
        // Something else may have changed too since it last looked.
        looked = nil
        closeCard()
        sending?.toNetwork.startOver()
        listening?.fromNetwork.startOver()
        toNetwork.startOver()
        fromNetwork.startOver()
    }

    private func beginSending() {
        toNetwork.close(card)
        toNetwork.startOver()
        sending?.outlet.stop()
        (lostClockSince, stuckSince, lastGood, packets) = (nil, nil, nil, nil)
        sending = setup.flatMap { $0.sends ? Sending($0, lastVersion: lastVersion, parts) : nil }
    }

    /// Usually everything goes on by itself.
    private func wakeUp(at now: Int64) {
        toNetwork.wakeUp(at: now)
        fromNetwork.wakeUp(at: now)
        looked = nil
    }

    // MARK: - The card

    /// `nil`: the driver is there, and has the channels it should have.
    private func prepareCard(_ setup: Setup, _ mayRename: Bool, at now: Int64) -> Reason? {
        guard let driver = state.driver else {
            closeCard()
            let since = withoutDriverSince ?? now
            withoutDriverSince = since
            if !state.isInstalled { return .cardNotInstalled }
            return now - since < Self.driverPatience ? .preparing : .cardNotLoaded
        }
        withoutDriverSince = nil
        return configure(driver, setup, mayRename, at: now)
    }

    /// `nil`: the card has the channels it should have.
    ///
    /// Its name is not worth waiting for. **With a new one the card goes away for a moment,** programs lose
    /// it, and macOS may take another one for its output. So that only happens when somebody has just set it
    /// up. A card with a wrong name works just as well.
    private func configure(
        _ driver: CardState.Driver, _ setup: Setup, _ mayRename: Bool, at now: Int64
    ) -> Reason? {
        let hasChannels = driver.channels == setup.channels
        let hasName = driver.name == setup.name
        if hasName, mayRename { listeners.named(setup.name) }
        // If the driver refuses the name, that must not go on for ever either.
        let isPatient = configuring.failures < CardLine.harmlessFailures
        let renames = mayRename && !hasName && (!hasChannels || isPatient)
        guard !hasChannels || renames else {
            if hasName || !mayRename { configuring.startOver() }
            return nil
        }
        if configuring.isDue(at: now) {
            if !hasChannels { closeCard() }
            card.configure(name: renames ? setup.name : nil, channels: setup.channels)
            configuring.failed(at: now)
            looked = nil
        }
        if hasChannels { return nil }
        return configuring.failures > CardLine.harmlessFailures ? .cardFails(0) : .preparing
    }

    private func closeCard() {
        toNetwork.close(card)
        fromNetwork.close(card)
    }

    /// `nil`: what programs play comes to us.
    private func takeSound(_ sending: Sending, at now: Int64) -> Reason? {
        switch state.mayTakeSound ? .granted : state.permission {
        case .granted: break
        case .denied:
            toNetwork.close(card)
            return .microphoneDenied
        case .undecided:
            // As long as macOS asks, no call that takes sound from the card would return.
            toNetwork.close(card)
            if !hasAsked { card.askForPermission() }
            hasAsked = true
            return .microphoneQuestion
        }
        return keepOpen(&toNetwork, at: now) { [card, frames] () throws(CardFailure) in
            try card.open(channels: sending.toNetwork.channels, frames: frames, into: sending.toNetwork)
        }
    }

    /// `nil`: what comes from the network goes to the inputs of the card, or there is nothing.
    private func playIncoming(_ listening: Listening, _ reason: Reason?, at now: Int64) -> Reason? {
        // Whoever wants nothing from the network should not notice that there is this side.
        guard reason == nil, listening.isNeeded else {
            fromNetwork.close(card)
            return reason
        }
        return keepOpen(&fromNetwork, at: now) { [card, frames] () throws(CardFailure) in
            try card.open(channels: listening.channels, frames: frames, from: listening.fromNetwork)
        }
    }

    private func keepOpen(
        _ line: inout CardLine, at now: Int64, _ open: () throws(CardFailure) -> Void
    ) -> Reason? {
        let reason = line.keepOpen(card, isIntact: state.intact.contains(line.side), at: now, open)
        // What the audio system said before that no longer counts.
        if line.isOpen { state.intact.insert(line.side) }
        return reason
    }

    /// Lets our own card run as fast as the network, or as the device that somebody has chosen. Then nothing
    /// has to be converted any more on the way between them. `true`: it does.
    ///
    /// **It only helps.** With an older driver everything works as without it: a `ClockBridge` makes up for
    /// any difference. The driver forgets every wish after ten seconds, and then goes back gently by itself.
    private func lead(at now: Int64) -> Bool {
        guard steered.map({ now - $0 >= Self.steersEvery }) ?? true else { return isLeading }
        steered = now
        guard state.driver?.version ?? 1 >= Self.driverWithClock, let source = parts.desk.lead(at: now)
        else {
            // Whoever comes next is somebody else.
            steering = CardSteering()
            isLeading = false
            return false
        }
        let speed = steering.wish(following: source, card: card.clock(), now: now)
        if let speed { card.lead(speed) }
        isLeading = speed != nil
        return isLeading
    }

    // MARK: - What goes out

    private func send(
        _ sending: Sending, _ setup: Setup, _ cardReason: Reason?, _ report: inout Report, at now: Int64
    ) -> Healer.Condition {
        let statuses = sending.outlet.status
        let all = sending.streams.map { statuses[$0.id] }
        noteVersions(all)
        cannotAnnounce = all.contains { $0?.announcementProblem != nil }
        // The card first: without it nothing helps.
        let reason = first([cardReason] + all.map { Self.reason($0, report) })
            ?? (parts.flows(sending.toNetwork, now) ? nil : .preparing)
        report.light = light(reason, isInTime(all, at: now) ? .green : .yellow, at: now)
        report.isSending = all.contains { $0?.state == .sending }
        report.gaps = Self.gaps(all.compactMap { $0?.gaps })
        if report.isSending {
            report.outgoingDelay = parts.delay(sending.delay, Int64(setup.sendDelay) * FrameTime.millisecond)
        }
        if sending.meter.takeHighest() > Self.silence { lastSound = now }
        report.isSounding = lastSound.map { now - $0 < Self.soundsFor } ?? false
        report.descriptions = all.enumerated().compactMap { slot, status in
            status?.announcement.map { Report.Description(name: setup.streamName(slot), text: $0.sdp) }
        }
        renewIfStuck(all, reason, at: now)
        return condition(of: all, report, at: now)
    }

    /// One thread sends all streams, so all of them have the same pauses. But every one loses packets of its
    /// own.
    private static func gaps(_ all: [SendingGaps]) -> OutgoingGaps? {
        guard !all.isEmpty else { return nil }
        return OutgoingGaps(
            stalls: all.map(\.stalls).max() ?? 0, longestStall: all.map(\.longestStall).max() ?? 0,
            leftOut: all.reduce(0) { $0 + $1.leftOut }, refused: all.reduce(0) { $0 + $1.refused })
    }

    /// `nil`: this stream goes out.
    private static func reason(_ status: SendingStatus?, _ report: Report) -> Reason? {
        switch status?.state {
        case nil: .preparing
        case .notAllowed:
            switch report.place {
            case .asking: .unknownNetwork
            case .nowhere(let problem): .network(problem)
            // It was allowed a moment ago, and the sender has not noticed it yet.
            case .allowed: .preparing
            case nil, .recognising, .refused: recognising(report)
            }
        case .listening: .checkingAddress
        case .sending: nil
        case .taken(let other): .addressTaken(by: other)
        case .targetNotAllowed: .addressNotAllowed
        // The cable is in, and an address may still come.
        case .problem(.noAddress) where report.place == .recognising: recognising(report)
        case .problem(let problem): .network(problem)
        }
    }

    private static func recognising(_ report: Report) -> Reason {
        report.lacksAddress ? .noNetworkAddress : .recognisingNetwork
    }

    /// Whoever listens only knows that there is no address. As long as the cable is in, one may still come.
    private static func withAddress(_ one: IncomingReport, _ report: Report) -> IncomingReport {
        guard one.state == .network(.noAddress), report.place == .recognising else { return one }
        var one = one
        one.state = report.lacksAddress ? .noNetworkAddress : .checking
        return one
    }

    private func noteVersions(_ all: [SendingStatus?]) {
        let highest = all.compactMap { $0?.announcement?.version }.max() ?? 0
        guard highest > lastVersion else { return }
        lastVersion = highest
        listeners.announced(highest)
    }

    private func isInTime(_ all: [SendingStatus?], at now: Int64) -> Bool {
        let paces = all.map { $0?.pace }
        let isLost = paces.contains { if case .networkLost = $0 { true } else { false } }
        lostClockSince = isLost ? lostClockSince ?? now : nil
        return paces.allSatisfy { pace in
            switch pace {
            case .network: true
            case .networkLost: now - (lostClockSince ?? now) < Self.clockPatience
            case .own, nil: false
            }
        }
    }

    /// Whatever can heal by itself has done so by then.
    private func renewIfStuck(_ all: [SendingStatus?], _ reason: Reason?, at now: Int64) {
        let isStuck = switch reason {
        case .preparing: true
        case .network(.portTaken), .network(.system): true
        default: all.contains(nil)
        }
        guard isStuck else {
            stuckSince = nil
            return
        }
        let since = stuckSince ?? now
        stuckSince = since
        if now - since >= Self.stuckPatience { beginSending() }
    }

    // MARK: - For the healer

    /// Begins this part anew, and leaves all others alone.
    func reopen(_ part: Healer.Part) {
        switch part {
        case .card:
            // Only the side that does not work.
            if toNetwork.isFailing { toNetwork.close(card) }
            if fromNetwork.isFailing { fromNetwork.close(card) }
            toNetwork.startOver()
            fromNetwork.startOver()
            configuring.startOver()
            looked = nil
        case .sending: beginSending()
        case .clock: parts.desk.reopenClock()
        case .receiving: listening?.reopen()
        case .network:
            guard let setup else { return }
            parts.desk.use(nil)
            parts.desk.use(setup.interface)
            // Its permit came from there.
            beginSending()
        }
    }

    private static let second = FrameTime.second

    /// Without an address, or if somebody has to answer, there is nothing to begin anew.
    private func network(_ setup: Setup, _ report: Report) -> Healer.Condition {
        guard setup.sends else { return .resting }
        return switch report.place {
        case .allowed: .fine
        case .asking, .refused, .nowhere: .resting
        // If a router does not answer, that takes a minute.
        case .recognising where report.isSending: .fine
        case .recognising: report.lacksAddress ? .resting : .missing(patience: 90 * Self.second)
        // Only a test has no desk.
        case nil: parts.desk is NoDesk ? .resting : .missing(patience: 15 * Self.second)
        }
    }

    /// If there is no clock at all, nothing is wrong with ours.
    private func clock(at now: Int64) -> Healer.Condition {
        let isThere = parts.desk.clockHeard.map { now - $0 < 5 * Self.second } ?? false
        return switch parts.desk.clock {
        case .following: .fine
        case .searching, .lost: isThere ? .missing(patience: 15 * Self.second) : .resting
        // It tries that again every two seconds, and only the other program can change it.
        case .problem(.portTaken), .problem(.noInterface), .problem(.noAddress): .resting
        case .problem: .missing(patience: 10 * Self.second)
        }
    }

    /// Both ways through it.
    private func condition(ofCard outputs: Reason?, _ inputs: Reason?, _ report: Report) -> Healer.Condition {
        let reasons = [outputs, inputs].compactMap(\.self)
        let isWanted = sending != nil && !isRefused || listening?.isNeeded == true
        guard isWanted, !reasons.isEmpty else { return isWanted ? .fine : .resting }
        if report.isCardOutdated { return .resting }
        let hasToAct = reasons.contains {
            [.cardNotInstalled, .microphoneQuestion, .microphoneDenied].contains($0)
        }
        // Right after a start the audio system may take a while.
        return hasToAct ? .resting : .missing(patience: (state.driver == nil ? 30 : 15) * Self.second)
    }

    /// Where sound may go out, packets have to go out.
    private func condition(of all: [SendingStatus?], _ report: Report, at now: Int64) -> Healer.Condition {
        let count = all.reduce(0) { $0 + ($1?.packets ?? 0) }
        if packets?.count != count { packets = (count, now) }
        // Without a desk everything is allowed.
        switch report.place {
        case .allowed, nil: break
        // If nobody has to be asked, it may already send.
        case .recognising where !all.contains { $0?.state == .notAllowed }: break
        case .asking, .refused, .recognising, .nowhere: return .resting
        }
        var condition = Healer.Condition.fine
        for status in all {
            switch status?.state {
            case .sending: break
            // Somebody has to decide, or to do something.
            case .taken, .targetNotAllowed, .problem(.notPermitted), .problem(.wiFi): return .resting
            // Twelve seconds, and after a failure it tries again after two.
            case .listening: condition = .missing(patience: 30 * Self.second)
            case nil, .notAllowed, .problem:
                if condition == .fine { condition = .missing(patience: 10 * Self.second) }
            }
        }
        let isStill = now - (packets?.time ?? now) >= 3 * Self.second
        return condition == .fine && isStill ? .missing(patience: 5 * Self.second) : condition
    }

    private func marks(_ report: Report, _ asleep: Int64) -> Set<Healer.Mark> {
        var marks: Set<Healer.Mark> = [.awake(asleep / (2 * Self.second))]
        if let address = parts.desk.address { marks.insert(.address(address)) }
        switch report.place {
        case .allowed(let one), .asking(let one), .refused(let one): marks.insert(.network(one.id))
        case nil, .recognising, .nowhere: break
        }
        if parts.desk.clockHeard != nil, case .following = parts.desk.clock { marks.insert(.clock) }
        if state.driver != nil { marks.insert(.card) }
        if !state.programs.isEmpty { marks.insert(.program) }
        return marks
    }

    // MARK: - The light

    /// The first one that somebody can do something about, or the first one of all.
    private func first(_ reasons: [Reason?]) -> Reason? {
        let all = reasons.compactMap(\.self)
        return all.first { !$0.isWaiting } ?? all.first
    }

    /// Why somebody who only listens hears nothing.
    private static func reasons(_ incoming: [IncomingReport]) -> [Reason?] {
        if incoming.isEmpty { return [.nothingChosen] }
        return incoming.map { report in
            switch report.state {
            case .playing, .silent: nil
            case .checking: .checkingStreams
            case .network(let problem): .network(problem)
            case .noNetworkAddress: .noNetworkAddress
            case .card(let reason): reason
            default: .incoming(name: report.stream.name, report.state)
            }
        }
    }

    private func light(_ reason: Reason?, _ good: Light, at now: Int64) -> Light {
        guard let reason else {
            lastGood = (good, now)
            return good
        }
        // Nobody can do anything about it, and it is probably over at once.
        if [.preparing, .checkingStreams, .recognisingNetwork].contains(reason), let lastGood,
            now - lastGood.time < Self.calmFor
        {
            return lastGood.light
        }
        return .orange(reason)
    }
}
