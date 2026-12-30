// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// Everything that comes in: from the streams of others to the inputs of the card. It knows nothing about
/// what goes out, and never sets the pace for it. Otherwise two computers could follow each other in a circle
/// (SPEC section 7).
final class Listening {
    /// A stream plays again within three seconds after its device or the cable is back (SPEC section 5).
    /// Whoever is away for longer is missing.
    static let patience = 3 * FrameTime.second
    /// If it still sends something that does not fit after so long, somebody should know.
    static let wrongPatience = 10 * FrameTime.second
    /// If something is stuck for so long that should heal by itself, it begins anew.
    private static let stuckPatience = 60 * FrameTime.second
    /// Most devices announce their streams every ten seconds.
    private static let recently = 60 * FrameTime.second

    let interface: String
    let channels: Int
    let fromNetwork: StreamInputs
    let search: any StreamSearch
    private let open: (_ interface: String, _ fromNetwork: StreamInputs) -> any StreamInlet
    /// See `Worker.Parts`.
    private let shownDelay: (_ measured: Int64?, _ wanted: Int64) -> Int64?
    /// `nil`: nobody has ever chosen anything.
    private(set) var inlet: (any StreamInlet)?

    private var setup: Setup?
    private var incoming = Incoming()
    private var wanted: [WantedStream] = []
    private var tracker = StreamTracker()
    /// Where these should go, until somebody has stored it.
    private var followed: [Int: IncomingStream] = [:]
    /// What was asked for last.
    private var arranged = [StreamInputs.Lane?](repeating: nil, count: Incoming.limit)
    private var delay = 0
    private var frames = 0
    /// Since each of them is connected, in nanoseconds, by slot.
    private var leastReserve: [Int: Int64] = [:]
    /// Packets that arrived in time for the receiver, but too late for the card.
    private var late: [Int: Int] = [:]
    private var timelines = Timelines()
    private var timings: [Receiver.Timing] = []
    /// What the devices of these send now, if we cannot take it.
    private var refused: [Int: IncomingState] = [:]
    /// Since then packets arrive that do not fit.
    private var wrongSince: [Int: Int64] = [:]
    /// Nothing has to fade out any more before something else can take its place.
    private var isArranged = true
    /// When each slot was last all right.
    private var lastGood: [Int: (stream: IncomingStream, time: Int64)] = [:]
    private var stuckSince: Int64?

    init(_ setup: Setup, _ parts: Worker.Parts) {
        interface = setup.interface
        channels = setup.channels
        fromNetwork = StreamInputs(channels: setup.channels)
        search = parts.openSearch(setup.interface)
        open = parts.openInlet
        shownDelay = parts.delay
    }

    /// Something of it should come to the card.
    var isNeeded: Bool { !wanted.isEmpty }

    /// Returns at once.
    func stop() {
        inlet?.stop()
        search.stop()
    }

    /// Only what has changed is touched. Everything else plays on.
    ///
    /// `frames`: so many the card takes at once.
    func listen(to new: Incoming, _ setup: Setup, frames: Int, at now: Int64) {
        // Whoever took one of our own streams back in would hear himself, and perhaps louder and louder.
        let streams = new.streams.filter { !setup.isOwn($0.group, $0.port) }
        let before = timelines.timelines
        timelines.arrange(
            streams,
            (inlet?.status ?? [:]).mapValues { status in
                ReceptionReport(
                    plays: [.playing, .silent].contains(status.stream.state),
                    hasDrifted: status.stream.drifts > 1,
                    source: status.source)
            })
        guard
            new != incoming || setup != self.setup || !isArranged || frames != self.frames
                || timelines.timelines != before
        else { return }
        for old in incoming.streams {
            // The same one, or where it was followed to.
            let isKept = new.streams.contains { stream in
                stream.slot == old.slot && [old, followed[old.slot]].contains { $0?.isAt(stream) == true }
            }
            if !isKept { tracker.forget(old.slot) }
            followed[old.slot] = nil
        }
        (incoming, self.setup, self.frames) = (new, setup, frames)
        let isNewDelay = delay != setup.receiveDelay
        delay = setup.receiveDelay
        fromNetwork.setDelay(delay)
        let places = timelines.timelines
        fromNetwork.use(places)
        var lanes = [StreamInputs.Lane?](repeating: nil, count: Incoming.limit)
        for stream in streams {
            let room = stream.room(on: channels)
            guard room > 0 else { continue }
            lanes[stream.slot] = StreamInputs.Lane(
                first: stream.firstInput - 1, channels: room, delay: stream.delay,
                timeline: places[stream.slot] ?? 0)
        }
        // The buffers may still remember something from before.
        if arranged != lanes || isNewDelay { noteReserves() }
        for slot in 0..<Incoming.limit
        where arranged[slot] != lanes[slot] || lanes[slot]?.delay == nil && isNewDelay {
            (leastReserve[slot], late[slot]) = (nil, nil)
        }
        arranged = lanes
        isArranged = fromNetwork.arrange(lanes, at: now)
        let (old, oldTimings) = (wanted, timings)
        wanted = streams.compactMap { stream in
            var wanted = stream.wanted
            wanted?.timeline = places[stream.slot] ?? 0
            return wanted
        }
        timings = (0..<Receiver.slots).map { timeline in
            let delays = streams.filter { places[$0.slot] == timeline }.map { $0.delay ?? delay }
            return SoundDelay.timing(delays, cardFrames: frames)
        }
        let isNew = inlet == nil && !wanted.isEmpty
        if isNew { inlet = open(interface, fromNetwork) }
        if isNew || timings != oldTimings { inlet?.set(timings) }
        if wanted != old { inlet?.want(wanted) }
    }

    private func noteReserves() {
        for (slot, new) in fromNetwork.takeTroubles().enumerated() where arranged[slot] != nil {
            if let least = new.leastReserve { leastReserve[slot] = min(least, leastReserve[slot] ?? .max) }
            late[slot, default: 0] += new.late
        }
    }

    /// How every stream is doing. `card`: why the card takes nothing right now.
    func reports(card: Reason?, at now: Int64) -> [IncomingReport] {
        let statuses = inlet?.status ?? [:]
        renewIfStuck(statuses, at: now)
        noteReserves()
        return incoming.streams.map { stream in
            let room = stream.room(on: channels)
            var report = IncomingReport(stream: stream, state: .own)
            guard setup?.isOwn(stream.group, stream.port) != true else { return report }
            let status = statuses[stream.slot] ?? ReceptionStatus()
            report.state = state(stream, status, at: now)
            report.isUnannounced = status.stream.unannouncedPayloadType != nil
            report.late = status.stream.late + (late[stream.slot] ?? 0)
            report.lost = status.stream.lost
            // As long as its device is off, there is none. When it is back, it counts from the beginning.
            if [.searching, .gone].contains(status.stream.state) { leastReserve[stream.slot] = nil }
            report.leastReserve = leastReserve[stream.slot]
            guard report.state.isFine else { return report }
            report.delay = shownDelay(
                fromNetwork.delay(of: stream.slot), Int64(stream.delay ?? delay) * FrameTime.millisecond)
            if room < stream.channels { report.state = .tooFewInputs(room) }
            if let card { report.state = card.isWaiting ? .checking : .card(card) }
            return report
        }
    }

    /// Looks whether any of them has gone to another address.
    func follow(at now: Int64, _ tell: (_ old: IncomingStream, _ new: IncomingStream) -> Void) {
        let (found, statuses) = (search.report.streams, inlet?.status ?? [:])
        tracker.note(found)
        for stream in incoming.streams {
            let status = statuses[stream.slot]?.stream ?? StreamStatus()
            let arrival = StreamTracker.Arrival(
                arrives: ![.searching, .gone].contains(status.state) || status.bytesPerFrame != nil,
                plays: [.playing, .silent].contains(status.state), bytesPerFrame: status.bytesPerFrame,
                wrongFor: wrongSince[stream.slot].map { now - $0 } ?? 0)
            let finding = tracker.look(stream, arrival, in: found, at: now) { group, port in
                setup?.isOwn(group, port) == true
                    || incoming.streams.contains {
                        $0.slot != stream.slot && $0.group == group && $0.port == port
                    }
            }
            refused[stream.slot] = nil
            var new: IncomingStream?
            switch finding {
            case .rename(let renamed): new = renamed
            case .follow(let entry):
                do throws(Incoming.Refusal) {
                    new = try incoming.adapted(stream, to: entry, on: channels)
                } catch { refused[stream.slot] = .refused(error, channels: entry.stream.channels) }
            case nil: break
            }
            guard let new, new != stream else { continue }
            followed[stream.slot] = new
            tell(stream, new)
        }
    }

    private func state(_ stream: IncomingStream, _ status: ReceptionStatus, at now: Int64) -> IncomingState {
        let slot = stream.slot
        if lastGood[slot]?.stream.wanted != stream.wanted {
            lastGood[slot] = (stream, now)
            wrongSince[slot] = nil
        }
        if let problem = status.problem { return .network(problem) }
        let wrong: IncomingState
        switch status.stream.state {
        case .playing, .silent:
            lastGood[slot]?.time = now
            wrongSince[slot] = nil
            return status.stream.state == .playing ? .playing : .silent
        case .searching, .gone:
            guard status.stream.bytesPerFrame != nil else {
                wrongSince[slot] = nil
                let away = now - (lastGood[slot]?.time ?? now)
                if away >= Self.wrongPatience, let refused = refused[slot] { return refused }
                return away < Self.patience ? .checking : .missing
            }
            // It is being looked at.
            wrong = .checking
        case .otherChannels(let count): wrong = .otherChannels(count)
        case .otherRate(let rate): wrong = .otherRate(rate)
        case .otherPayloadType, .unreadable: wrong = .unreadable
        }
        // Usually its device has just changed something, and it plays again in a moment.
        let since = wrongSince[slot] ?? now
        wrongSince[slot] = since
        return now - since < Self.wrongPatience ? .checking : refused[slot] ?? wrong
    }

    /// The receiver keeps trying by itself. Only if the system had no thread for it, somebody must begin
    /// anew.
    private func renewIfStuck(_ statuses: [Int: ReceptionStatus], at now: Int64) {
        let isStuck = statuses.values.contains { if case .system = $0.problem { true } else { false } }
        guard isStuck else {
            stuckSince = nil
            return
        }
        let since = stuckSince ?? now
        stuckSince = since
        guard now - since >= Self.stuckPatience else { return }
        reopen()
    }

    /// Fetches everything anew. Whatever plays pauses for a moment.
    func reopen() {
        stuckSince = nil
        guard let old = inlet else { return }
        old.stop()
        inlet = open(interface, fromNetwork)
        inlet?.set(timings)
        inlet?.want(wanted)
    }

    /// For the `Healer`. If a device is off, nothing is wrong here. But if it says that it sends, and nothing
    /// comes, perhaps something is. As long as any of them plays, nobody may begin all of them anew.
    func condition(_ reports: [IncomingReport], at now: Int64) -> Healer.Condition {
        let states = reports.map(\.state)
        guard !states.contains(where: { $0.isFine || $0.isPlaying }) else { return .fine }
        if states.contains(where: { if case .network(.system) = $0 { true } else { false } }) {
            return .missing(patience: 10 * FrameTime.second)
        }
        let found = search.report.streams.filter { now - $0.heard < Self.recently }
        let isMissing = reports.contains { one in
            one.state == .missing && found.contains {
                IPv4.number($0.stream.group) == one.stream.group && $0.stream.port == one.stream.port
            }
        }
        return isMissing ? .missing(patience: 20 * FrameTime.second) : .resting
    }
}

extension IncomingStream {
    fileprivate func isAt(_ other: IncomingStream) -> Bool { group == other.group && port == other.port }
}
