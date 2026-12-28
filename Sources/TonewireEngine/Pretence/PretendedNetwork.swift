// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Synchronization
import TonewireCore
import TonewireNet

/// A network that does not exist. Nothing ever goes out. It only says what a `StreamSender` would say. For
/// tests and for `--demo`.
public final class PretendedNetwork: Sendable {
    struct Content {
        var problem: NetworkProblem?
        /// Somebody else sends to these addresses.
        var taken: [UInt32: UInt32] = [:]
        /// `nil`: nobody gives the time.
        var clock: PTPClock?
        var lostClock: PTPClock?
        /// How long it listens before it sends.
        var listensFor = 12 * FrameTime.second

        // What a test wants to know.
        var outlets = 0
        var wakings = 0
        /// All that have begun and not ended.
        var open: Set<Int> = []
        var sources: [UInt64: any BlockSource] = [:]
    }

    static let clock = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0")!

    private let content = Mutex(Content())
    private let time: @Sendable () -> Int64

    public init(time: @escaping @Sendable () -> Int64 = { HostClock.now }) { self.time = time }

    func change<T: Sendable>(_ change: (inout Content) -> T) -> T { content.withLock { change(&$0) } }
    var now: Content { content.withLock(\.self) }

    func loseClock() { change { ($0.lostClock, $0.clock) = ($0.clock, nil) } }

    @Sendable public func open(_ interface: String) -> any StreamOutlet {
        let number = change { content in
            content.outlets += 1
            content.open.insert(content.outlets)
            return content.outlets
        }
        return Outlet(network: self, number: number, interface: interface)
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

        init(network: PretendedNetwork, number: Int, interface: String) {
            (self.network, self.number, self.interface) = (network, number, interface)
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

        func wakeUp() { network.change { $0.wakings += 1 } }

        var status: [UInt64: SendingStatus] {
            let (network, now) = (network.now, network.time())
            return lines.withLock { lines in
                for i in lines.indices { Self.goOn(&lines[i], network, now) }
                return Dictionary(
                    uniqueKeysWithValues: lines.map { ($0.stream.id, Self.status($0, network)) })
            }
        }

        private static func goOn(_ line: inout Line, _ network: Content, _ now: Int64) {
            let isFree = network.taken[line.stream.target?.group ?? 0] == nil
            if network.problem != nil || !line.isSending && !isFree { line.since = now }
            if now - line.since >= network.listensFor { line.isSending = true }
        }

        private static func status(_ line: Line, _ network: Content) -> SendingStatus {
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
            return SendingStatus(state: .sending, announcement: announcement, pace: pace)
        }
    }
}
#endif
