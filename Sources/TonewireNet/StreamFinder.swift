// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Listens to what is being announced on the network (SAP, SPEC section 4). It never sends anything.
///
/// It only makes a list. What happens here never stops a stream that is playing.
public final class StreamFinder: Sendable {
    public struct Report: Equatable, Sendable {
        /// Everything that is being announced, or was until recently. Some talkers repeat themselves only every
        /// few minutes, so ask `seenRecently` instead of expecting that a quiet one is gone.
        public var streams: [AnnouncementList.Entry] = []
        /// Why nothing can be found. `nil`: from our side everything is fine.
        public var problem: NetworkProblem?

        public init(streams: [AnnouncementList.Entry] = [], problem: NetworkProblem? = nil) {
            self.streams = streams
            self.problem = problem
        }
    }

    private static let lookAgainAfter = 2 * FrameTime.second
    /// Talkers repeat themselves about every ten seconds. If nothing comes for long, the network may no longer
    /// know that we are listening.
    private static let joinAgainAfter = 30 * FrameTime.second
    private static let atOnce = 1000

    /// Where it listens. Only tests use anything else than the interface.
    struct Source: Sendable {
        var interface: String
        var group = SendTarget.announcementGroup
        var port = SendTarget.announcementPort
        var look: Reception.Look = NetworkPlace.now
        var open: Reception.Open = Reception.openSocket
        var now: @Sendable () -> Int64 = { HostClock.now }
    }

    private final class Search: Sendable {
        let isClosing = Atomic(false)
        let joins = Atomic(0)
    }

    private let latest = Mutex(Report())
    private let source: Source
    /// When it is replaced, the one before stops.
    private let search = Mutex<Search?>(nil)

    /// `interface` is the name the system uses, for example `en7`. Only there it joins the group
    /// (SPEC section 5).
    public convenience init(interface: String) { self.init(Source(interface: interface)) }

    init(_ source: Source) { self.source = source }

    deinit { stop() }

    /// Calls `report` on some thread, whenever something has changed, always with everything. Before the first
    /// call the list is empty and there is no problem.
    ///
    /// If something does not work, it keeps trying by itself. Only if the system has no thread for it, it
    /// reports that at once and does nothing more.
    public func start(_ report: @escaping @Sendable (Report) -> Void) {
        let new = Search()
        search.withLock { search in
            search?.isClosing.store(true, ordering: .relaxed)
            search = new
        }
        let error = startThread("Tonewire find") { [source, weak self] in
            Self.run(new, source, { new in self?.latest.withLock { $0 = new } }, report)
        }
        if error != 0 { report(Report(problem: NetworkProblem(number: error))) }
    }

    /// The same as in the last report, but it also knows when everything was announced last.
    public var current: Report { latest.withLock(\.self) }

    /// After that at most one more report comes, one that was already underway.
    public func stop() {
        search.withLock { search in
            search?.isClosing.store(true, ordering: .relaxed)
            search = nil
        }
    }

    /// For tests: how often it has joined the group and the network was told.
    var joins: Int { search.withLock { $0?.joins.load(ordering: .relaxed) } ?? 0 }

    private static func run(
        _ search: Search, _ source: Source, _ note: (Report) -> Void, _ report: (Report) -> Void
    ) {
        let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
        let details = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.detailsLimit, alignment: 16)
        var list = AnnouncementList()
        var reported = Report()
        var problem: NetworkProblem?
        var socket: GroupSocket?
        /// Where we have joined. `nil`: nowhere.
        var joined: NetworkPlace?
        var looked: Int64?
        var last: Int64 = 0
        defer {
            socket?.close()
            packet.deallocate()
            details.deallocate()
        }
        while !search.isClosing.load(ordering: .relaxed) {
            let now = source.now()
            if looked.map({ now - $0 >= lookAgainAfter }) ?? true {
                looked = now
                // If any of this does not work, for example because another program keeps the port for itself,
                // it tries again in two seconds.
                do throws(GroupSocket.Failure) {
                    let place = source.look(source.interface)
                    let open = if let socket { socket } else { try source.open(source.group, source.port) }
                    socket = open
                    // Also when the cable is back: then the network does not know us yet.
                    if place != joined || now - last >= joinAgainAfter {
                        if let joined { open.leave(joined.interface) }
                        joined = nil
                        last = now
                        if let place {
                            if try open.join(on: place.interface) { search.joins.add(1, ordering: .relaxed) }
                            joined = place
                        }
                    }
                    problem = place == nil ? .noInterface : place?.address == nil ? .noAddress : nil
                } catch {
                    problem = NetworkProblem(number: error.number)
                }
            }
            if let open = socket {
                var event = pollfd(fd: open.descriptor, events: Int16(POLLIN), revents: 0)
                poll(&event, 1, 200)
                // Not endlessly, even if somebody floods the network.
                reading: for _ in 0..<atOnce {
                    switch open.read(packet, details: details) {
                    case .nothing:
                        break reading
                    case .foreign:
                        continue
                    case .packet(let length, _, _):
                        last = now
                        let bytes = UnsafeRawBufferPointer(rebasing: packet[..<length])
                        if let new = Announcement(bytes) { list.take(new, at: now) }
                    case .broken(let number):
                        open.close()
                        (socket, joined, problem) = (nil, nil, NetworkProblem(number: number))
                        break reading
                    }
                }
            } else {
                usleep(200_000)
            }
            let new = Report(streams: list.list(at: now), problem: problem)
            if !search.isClosing.load(ordering: .relaxed) { note(new) }
            guard new != reported, !search.isClosing.load(ordering: .relaxed) else { continue }
            reported = new
            report(new)
        }
    }
}
