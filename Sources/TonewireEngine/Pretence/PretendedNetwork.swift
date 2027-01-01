// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Darwin
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// A network that does not exist. Nothing ever goes out, and nothing comes in. It only says what a
/// `StreamSender`, a `StreamReceiver` and a `StreamFinder` would say. For tests and for `--demo`.
public final class PretendedNetwork: Sendable {
    struct Content {
        var problem: NetworkProblem?
        /// Somebody else sends to these addresses.
        var taken: [UInt32: UInt32] = [:]
        /// `nil`: nobody gives the time.
        var clock: PTPClock?
        var lostClock: PTPClock?
        /// Of every stream that goes out.
        var gaps = SendingGaps()
        /// They say that they send, but nothing goes out.
        var isStill = false
        /// How long it listens before it sends.
        var listensFor = 12 * FrameTime.second
        /// What others announce.
        var found: [AnnouncementList.Entry] = []
        /// How their streams arrive, by address. Whoever is not in it does not send.
        var arriving: [String: StreamStatus] = [:]

        // What a test wants to know.
        var outlets = 0
        /// Where the last one of them sends.
        var interface: String?
        /// All that have begun and not ended.
        var open: Set<Int> = []
        var sources: [UInt64: any BlockSource] = [:]
        var inlets = 0
        var openInlets: Set<Int> = []
        /// By timeline, as the engine has said last.
        var timings: [Receiver.Timing] = []
        /// Where the packets for these addresses really come from. The others say nothing about it.
        var origins: [String: UInt32] = [:]
        /// What really comes to these addresses. Elsewhere it is always what somebody expects.
        var sent: [String: Sound] = [:]
        var openSearches = 0
        /// What was asked for last.
        var wanted: [WantedStream] = []
        /// How often somebody asked for something else.
        var wishes = 0
    }

    static let clock = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0")!

    private let content = Mutex(Content())
    private let time: @Sendable () -> Int64

    public init(time: @escaping @Sendable () -> Int64 = { HostClock.now }) { self.time = time }

    func change<T: Sendable>(_ change: (inout Content) -> T) -> T { content.withLock { change(&$0) } }
    var now: Content { content.withLock(\.self) }

    func loseClock() { change { ($0.lostClock, $0.clock) = ($0.clock, nil) } }

    // MARK: - Going out

    @Sendable public func open(_ interface: String) -> any StreamOutlet { open(interface) { true } }

    /// `isAllowed`: whether anything may go out where this computer is.
    func open(_ interface: String, _ isAllowed: @escaping @Sendable () -> Bool) -> any StreamOutlet {
        let number = change { content in
            content.outlets += 1
            content.interface = interface
            content.open.insert(content.outlets)
            return content.outlets
        }
        return Outlet(network: self, number: number, interface: interface, isAllowed: isAllowed)
    }

    private final class Outlet: StreamOutlet {
        private struct Line {
            var stream: OwnStream
            /// Since when it listens or sends without a problem.
            var since: Int64
            var isSending = false
        }

        private let network: PretendedNetwork
        private let number: Int
        private let interface: String
        private let lines = Mutex<[Line]>([])

        private let isAllowed: @Sendable () -> Bool

        init(
            network: PretendedNetwork, number: Int, interface: String,
            isAllowed: @escaping @Sendable () -> Bool
        ) {
            (self.network, self.number, self.interface) = (network, number, interface)
            self.isAllowed = isAllowed
        }

        func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
            network.change { $0.sources[stream.id] = source }
            return lines.withLock { lines in
                guard lines.count < StreamSender.limit else { return false }
                lines.append(Line(stream: stream, since: network.time()))
                return true
            }
        }

        func stop() {
            lines.withLock { $0 = [] }
            network.change { _ = $0.open.remove(number) }
        }

        var status: [UInt64: SendingStatus] {
            let (network, now, isAllowed) = (network.now, network.time(), isAllowed())
            return lines.withLock { lines in
                guard isAllowed else {
                    // Whoever may go on later begins from the start.
                    for i in lines.indices { (lines[i].since, lines[i].isSending) = (now, false) }
                    return Dictionary(
                        uniqueKeysWithValues: lines.map { ($0.stream.id, SendingStatus(state: .notAllowed)) })
                }
                for i in lines.indices { Self.goOn(&lines[i], network, now) }
                return Dictionary(
                    uniqueKeysWithValues: lines.map { ($0.stream.id, Self.status($0, network, now)) })
            }
        }

        private static func goOn(_ line: inout Line, _ network: Content, _ now: Int64) {
            let isFree = network.taken[line.stream.target?.group ?? 0] == nil
            if network.problem != nil || !line.isSending && !isFree { line.since = now }
            if now - line.since >= network.listensFor { line.isSending = true }
        }

        private static func status(_ line: Line, _ network: Content, _ now: Int64) -> SendingStatus {
            guard let target = line.stream.target else { return SendingStatus(state: .targetNotAllowed) }
            if let problem = network.problem { return SendingStatus(state: .problem(problem)) }
            guard line.isSending else {
                let other = network.taken[target.group]
                return SendingStatus(state: other.map { .taken(by: $0) } ?? .listening)
            }
            let announcement = OwnAnnouncement(
                id: line.stream.id, name: line.stream.name, target: target,
                source: IPv4.number("192.0.2.10")!,
                format: line.stream.format, channels: line.stream.channels,
                clock: network.clock.map(OwnClock.following) ?? .free(port: nil), version: 4_000_000_000)
            let pace: SendingPace = network.clock.map(SendingPace.network)
                ?? network.lostClock.map(SendingPace.networkLost) ?? .own
            return SendingStatus(
                state: .sending, announcement: announcement, pace: pace, gaps: network.gaps,
                packets: network.isStill ? 0 : Int(now / FrameTime.millisecond))
        }
    }

    // MARK: - Coming in

    @Sendable public func listen(_ interface: String, _: StreamInputs) -> any StreamInlet {
        let number = change { content in
            content.inlets += 1
            content.openInlets.insert(content.inlets)
            return content.inlets
        }
        return Inlet(network: self, number: number)
    }

    private final class Inlet: StreamInlet {
        private let network: PretendedNetwork
        private let number: Int
        private let wanted = Mutex<[WantedStream]>([])

        init(network: PretendedNetwork, number: Int) { (self.network, self.number) = (network, number) }

        func want(_ streams: [WantedStream]) {
            wanted.withLock { $0 = streams }
            network.change { content in
                content.wanted = streams
                content.wishes += 1
            }
        }

        func set(_ timings: [Receiver.Timing]) { network.change { $0.timings = timings } }
        func stop() { network.change { _ = $0.openInlets.remove(number) } }

        var status: [Int: ReceptionStatus] {
            let network = network.now
            return Dictionary(uniqueKeysWithValues: wanted.withLock(\.self).map { stream in
                let place = "\(stream.group):\(stream.port)"
                let status = network.sent[place].flatMap { $0.status(for: stream.expected) }
                    ?? network.arriving[place] ?? StreamStatus()
                return (stream.slot, ReceptionStatus(
                    problem: network.problem, stream: status, source: network.origins[place]))
            })
        }

        /// Something that looks like music, but only for those that play.
        func takePeak(of channel: NetworkChannel) -> Float {
            guard status[channel.slot]?.problem == nil, status[channel.slot]?.stream.state == .playing
            else { return 0 }
            let time = Double(network.time()) / 1e9
            let swing = 0.5 + 0.35 * sin(time * (2.3 + 0.3 * Double(channel.slot * 8 + channel.channel)))
            return Float(swing * swing)
        }
    }

    @Sendable public func search(_ interface: String) -> any StreamSearch {
        change { $0.openSearches += 1 }
        return Search(network: self)
    }

    private struct Search: StreamSearch {
        let network: PretendedNetwork
        func stop() { network.change { $0.openSearches -= 1 } }
        var report: StreamFinder.Report {
            let content = network.now
            return StreamFinder.Report(
                streams: content.problem == nil ? content.found : [], problem: content.problem)
        }
    }

    /// What the packets of a device contain, whatever it announces.
    struct Sound {
        var channels: Int
        var format = SampleFormat.l24

        /// `nil`: it is as expected.
        fileprivate func status(for expected: ExpectedStream) -> StreamStatus? {
            guard expected.channels != channels || expected.format != format else { return nil }
            return StreamStatus(
                state: expected.format == format ? .otherChannels(channels) : .unreadable,
                bytesPerFrame: channels * (format.bytesPerSample ?? 1))
        }
    }

    /// Somebody announces a stream, and it arrives like this. `nil`: nothing comes.
    public func announce(
        _ name: String, _ group: String, port: UInt16 = 5004, channels: Int = 2, rate: Int = 48_000,
        format: String = "L24", source: String = "192.0.2.50", seenRecently: Bool = true,
        session: UInt64? = nil, clock: String? = nil, arrives state: StreamState? = .playing
    ) {
        let now = time()
        change { content in
            content.found.removeAll { $0.stream.group == group && $0.stream.port == port }
            content.found.append(AnnouncementList.Entry(
                stream: Announcement.Stream(
                    name: name, group: group, port: port, channels: channels, rate: rate,
                    format: SampleFormat(name: format), payloadType: 98, clock: clock),
                source: IPv4.number(source)!, seenRecently: seenRecently,
                identity: session.map { Announcement.Identity(session: $0, origin: source) }, heard: now))
            content.found.sort { ($0.stream.name, $0.stream.group) < ($1.stream.name, $1.stream.group) }
            content.arriving["\(group):\(port)"] = state.map { StreamStatus(state: $0) }
        }
    }
}
#endif
