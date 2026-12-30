// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Follows the clock that a network shares (PTPv2, SPEC section 7), so that a `StreamSender` can send in its
/// time.
///
/// **It only listens.** It never asks the clock anything, so it can never lead, and nobody notices that it
/// follows. The system only tells the network that this computer wants to hear the group, as for every other
/// group.
///
/// If something does not work, it keeps trying for ever, by itself.
public final class NetworkClock: Sendable {
    public enum Status: Equatable, Sendable {
        /// It has not found any clock yet. With one, that takes one or two seconds.
        case searching
        case following(PTPClock)
        /// This one was the last, and it has stopped. As soon as there is one again, it follows.
        case lost(PTPClock)
        case problem(NetworkProblem)
    }

    /// What a real-time thread wants to know.
    struct Reading {
        /// The last one that is known.
        var clock: ClockEstimator.Clock
        /// It has just been confirmed. Otherwise only its speed is still worth something.
        var isFresh: Bool
        /// Another number means that it has another name now, see `name(_:)`.
        var name: Int
    }

    /// Where it listens. Only tests use anything else than the interface and the domain.
    struct Source: Sendable {
        var interface: String
        var domain: UInt8 = 0
        /// 224.0.1.129, where every PTPv2 clock sends.
        var group: UInt32 = 0xE000_0181
        /// The first one is for `Sync`, the second one for everything whose arrival does not matter.
        var ports: [UInt16] = [319, 320]
        var look: Reception.Look = NetworkPlace.now
        var open: Reception.Open = NetworkClock.openSocket
        /// If nothing comes for so long, the network may no longer know that we are listening.
        var joinAgainAfter = 30 * FrameTime.second
    }

    private final class Search: Sendable {
        let isClosing = Atomic(false)
    }

    /// The thread holds on to this, but not to the clock itself. So whoever lets go of the clock ends it.
    private final class Shared: Sendable {
        let board = ClockBoard()
        /// When it is replaced, the one before stops, and never writes anything again.
        let search = Mutex<Search?>(nil)
        let status = Mutex(Status.searching)
        /// The last ones, with their numbers.
        let names = Mutex<[(number: Int, name: PTPClock)]>([])
        let joins = Atomic(0)
        /// When a clock last said anything. 0: never.
        let heard = Atomic<Int64>(0)
    }

    private static let lookAgainAfter = FrameTime.second / 2
    private static let tryAgainAfter = 2 * FrameTime.second
    private static let atOnce = 1000
    private static let rememberedNames = 16

    private let source: Source
    private let shared = Shared()

    /// Does nothing until `start` is called.
    ///
    /// - Parameters:
    ///   - interface: The name the system uses, for example `en7`. Take the same one as for the
    ///     `StreamSender`.
    ///   - domain: 0 to 127. Several clocks can share a network, each of them in a domain of its own.
    public convenience init(interface: String, domain: UInt8 = 0) {
        self.init(Source(interface: interface, domain: domain))
    }

    init(_ source: Source) { self.source = source }

    deinit { stop() }

    /// Ports below 1024 can only be opened for all addresses together. For the address of one group, macOS
    /// wants an administrator. So this socket may also get what is meant for this computer alone. It throws
    /// that away, but if it was the first one on the port, the system gives it to nobody else.
    @Sendable static func openSocket(
        _ group: UInt32, _ port: UInt16
    ) throws(GroupSocket.Failure) -> GroupSocket {
        try GroupSocket(group: group, port: port, localAddress: INADDR_ANY)
    }

    /// Returns at once. If it already runs, it begins anew.
    public func start() {
        let new = Search()
        shared.search.withLock { search in
            search?.isClosing.store(true, ordering: .relaxed)
            search = new
            shared.board.expire()
            shared.status.withLock { $0 = .searching }
        }
        let error = startThread("Tonewire clock") { [source, shared] in Self.run(new, source, shared) }
        if error != 0 { shared.status.withLock { $0 = .problem(NetworkProblem(number: error)) } }
    }

    /// Whoever follows it goes on at the last speed.
    public func stop() {
        shared.search.withLock { search in
            search?.isClosing.store(true, ordering: .relaxed)
            search = nil
            shared.board.expire()
            shared.status.withLock { $0 = .searching }
        }
    }

    public var status: Status { shared.status.withLock(\.self) }

    /// When any clock last said something, on the `HostClock`. If it is not followed all the same, something
    /// is wrong. `nil`: never.
    public var lastHeard: Int64? {
        let heard = shared.heard.load(ordering: .relaxed)
        return heard > 0 ? heard : nil
    }

    // MARK: - For a sender

    /// Takes no lock, waits for nobody and allocates no memory. `nil`: there has never been a clock.
    func reading(at now: Int64) -> Reading? {
        shared.board.read().map { Reading(clock: $0.clock, isFresh: now <= $0.isValidUntil, name: $0.name) }
    }

    /// Not for real-time threads. `nil`: there has never been such a number, or that was long ago.
    func name(_ number: Int) -> PTPClock? {
        shared.names.withLock { names in names.last { $0.number == number }?.name }
    }

    /// For tests: how often it has joined the group and the network was told.
    var joins: Int { shared.joins.load(ordering: .relaxed) }

    // MARK: - The thread that listens

    private static func run(_ search: Search, _ source: Source, _ shared: Shared) {
        let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
        let details = UnsafeMutableRawBufferPointer.allocate(
            byteCount: GroupSocket.detailsLimit, alignment: 16)
        // It stays the same when the cable is out. So after that, the speed is still known.
        var listener = PTPListener(domain: source.domain)
        var followed: PTPListener.Followed?
        /// In the order of the ports. Either all of them are open or none.
        var ears: [GroupSocket] = []
        var place: NetworkPlace?
        var problem: NetworkProblem?
        var looked: Int64?
        var opened: Int64 = 0
        var heard: Int64 = 0
        func close() {
            for ear in ears { ear.close() }
            ears = []
        }
        defer {
            close()
            packet.deallocate()
            details.deallocate()
        }
        while !search.isClosing.load(ordering: .relaxed) {
            let now = HostClock.now
            if looked.map({ now - $0 >= lookAgainAfter }) ?? true {
                looked = now
                let new = source.look(source.interface)
                let isMissing = ears.isEmpty && now - opened >= tryAgainAfter
                if new != place || isMissing || now - max(heard, opened) >= source.joinAgainAfter {
                    close()
                    (place, opened) = (new, now)
                    problem = new == nil ? .noInterface : new?.address == nil ? .noAddress : nil
                    if let new {
                        do throws(GroupSocket.Failure) {
                            try open(source, on: new.interface, shared, &ears)
                        } catch {
                            close()
                            problem = NetworkProblem(number: error.number)
                        }
                    }
                }
            }
            guard !ears.isEmpty else {
                tell(&followed, listener.followed(at: now), problem, search, shared)
                usleep(200_000)
                continue
            }
            var events = ears.map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
            poll(&events, nfds_t(events.count), 200)
            reading: for ear in ears {
                // Not endlessly, even if somebody floods the network.
                for _ in 0..<atOnce {
                    switch ear.read(packet, details: details) {
                    case .nothing:
                        continue reading
                    case .foreign:
                        continue
                    case .packet(let length, _, let arrival):
                        heard = now
                        listener.take(UnsafeRawBufferPointer(rebasing: packet[..<length]), arrival: arrival)
                    case .broken(let number):
                        close()
                        (problem, opened) = (NetworkProblem(number: number), now)
                        break reading
                    }
                }
            }
            if let last = listener.lastHeard { shared.heard.store(last, ordering: .relaxed) }
            tell(&followed, listener.followed(at: HostClock.now), problem, search, shared)
        }
    }

    private static func open(
        _ source: Source, on interface: UInt32, _ shared: Shared, _ ears: inout [GroupSocket]
    ) throws(GroupSocket.Failure) {
        for port in source.ports {
            let new = try source.open(source.group, port)
            ears.append(new)
            if try new.join(on: interface) { shared.joins.add(1, ordering: .relaxed) }
        }
    }

    /// Writes down what is true now, unless somebody has stopped it or started it anew.
    private static func tell(
        _ last: inout PTPListener.Followed?, _ new: PTPListener.Followed?, _ problem: NetworkProblem?,
        _ search: Search, _ shared: Shared
    ) {
        shared.search.withLock { current in
            guard current === search else { return }
            if let new, new != last {
                let number = shared.names.withLock { names in
                    if let last = names.last, last.name == new.name { return last.number }
                    let number = (names.last?.number ?? 0) + 1
                    names.append((number, new.name))
                    if names.count > rememberedNames { names.removeFirst() }
                    return number
                }
                shared.board.note(new.clock, name: number, isValidUntil: new.isValidUntil)
                last = new
            }
            let isFollowing = last.map { HostClock.now <= $0.isValidUntil } ?? false
            let status: Status = if let problem { .problem(problem) } else if let last {
                isFollowing ? .following(last.name) : .lost(last.name)
            } else { .searching }
            shared.status.withLock { $0 = status }
        }
    }
}
