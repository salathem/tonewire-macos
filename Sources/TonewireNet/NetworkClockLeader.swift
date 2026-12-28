// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Something that runs at a speed of its own, for example a sound card. A leader and our own streams can
/// follow it.
public protocol PaceSource: Sendable {
    /// So much faster than the clock of this computer it runs: `0.00001` is ten millionths faster. `nil`:
    /// nobody knows at the moment. A real-time thread asks for it, so it must take no lock and allocate no
    /// memory.
    var speed: Double? { get }
}

/// Makes this computer the clock of a network that has none (PTPv2, SPEC section 7), so that several devices
/// can run in the same time without a console.
///
/// **This is the only file in the package that can send a network clock.** It is made so that it cannot
/// disturb a network that has one:
/// - It is off until the user turns it on, and that counts only for the network where they did it. The
///   `NetworkWatch` knows where that is, and without its `permit` nothing goes out.
/// - Before anything goes out, it listens for at least twelve seconds. If there is any other clock, it stays
///   silent, even if it were the better one, and it stops as soon as one shows up.
/// - It never leads over Wi-Fi. After every change of the cable or the address, and after sleep, it listens
///   again.
///
/// Whoever wants to follow it needs nothing else than for any other clock. That includes our own streams: a
/// `NetworkClock` on the same interface finds it like all others, and a `StreamSender` names it.
///
/// ```swift
/// let watch = NetworkWatch(interface: "en7", networks: stored, wantsToSend: true)
/// let leader = NetworkClockLeader(interface: "en7", permit: watch.permit)
/// leader.start()
/// // When the user turns the switch on, once per network:
/// watch.giveClock(true)
/// ```
public final class NetworkClockLeader: Sendable {
    public enum Status: Equatable, Sendable {
        /// Nobody has turned it on in this network.
        case off
        /// Whether there is another clock. If none shows up, it leads after so many seconds.
        case listening(secondsLeft: Int)
        case leading(PTPClock)
        /// Another clock is there, so it is silent. `nil`: that one has not said its name yet.
        case following(PTPClock?)
        /// It does not work here for now, and this is why. As soon as it does, it goes on by itself.
        case problem(NetworkProblem)
    }

    /// What is usual. Only tests change more than the first four.
    struct Setup: Sendable {
        var interface: String
        var permit: SendPermit
        var domain: UInt8 = 0
        var pace: (any PaceSource)?
        /// 224.0.1.129, where every PTPv2 clock sends.
        var group: UInt32 = 0xE000_0181
        /// The first one is for `Sync` and for questions, the second one for everything else.
        var ports: [UInt16] = [319, 320]
        /// How many routers a message may pass, plus one. A clock never leaves its own network.
        var reach: UInt8 = 1
        /// The most urgent class, as usual for clocks (SPEC section 3).
        var dscp: UInt8 = 46
        var listenFor = 12 * FrameTime.second
        /// By chance it takes up to so much longer. Then two that were turned on together do not begin
        /// together.
        var listenLonger = 2 * FrameTime.second
        var introduceFor = 3 * FrameTime.second
        /// `nil`: from the hardware address of the interface.
        var identity: UInt64?
        var look: @Sendable (_ interface: String) -> SendPlace? = SendPlace.now
        var open: Reception.Open = NetworkClock.openSocket
        /// How long the computer has slept since it was switched on. The clock we use stands still then.
        var slept: @Sendable () -> Int64 = {
            HostClock.time(ofTicks: mach_continuous_time()) - HostClock.now
        }
        /// In nanoseconds since 1970. It is only asked for a time to begin with.
        var timeOfDay: @Sendable () -> Int64 = { Int64(clock_gettime_nsec_np(CLOCK_REALTIME)) }
        /// Only for tests: gets a copy of the time whenever it goes on. It cannot change anything.
        var showTime: (@Sendable (LeaderTime) -> Void)?
    }

    private final class Run: Sendable {
        let isClosing = Atomic(false)
        let isFinished = Atomic(false)
    }

    /// The thread holds on to this, but not to the leader itself.
    private final class Shared: Sendable {
        let status = Mutex(Status.off)
        let run = Mutex<Run?>(nil)
        let waker = Waker()
    }

    private let setup: Setup
    private let shared = Shared()

    /// Does nothing until `start` is called, and nothing goes out before the `permit` allows it.
    ///
    /// - Parameters:
    ///   - interface: The same one as for the `NetworkWatch`, for example `en7`.
    ///   - permit: Of that watch. Leading the clock has a permission of its own, see
    ///     `NetworkWatch.giveClock`.
    ///   - domain: 0 to 127, the same one as for the `NetworkClock`.
    ///   - pace: Runs as fast as this. `nil`: as the clock of this computer.
    public convenience init(
        interface: String, permit: SendPermit, domain: UInt8 = 0, pace: (any PaceSource)? = nil
    ) {
        self.init(Setup(interface: interface, permit: permit, domain: domain, pace: pace))
    }

    init(_ setup: Setup) { self.setup = setup }

    deinit { stop() }

    public var status: Status { shared.status.withLock(\.self) }

    // MARK: - Running

    /// Returns at once. If it already runs, nothing happens.
    public func start() {
        shared.run.withLock { run in
            guard run == nil else { return }
            let new = Run()
            // It has little to do, but what it says about the time of a message must be right.
            let error = startThread("Tonewire leader", isRealTime: true) { [setup, shared] in
                Self.lead(new, setup, shared)
                new.isFinished.store(true, ordering: .releasing)
            }
            if error == 0 { run = new } else {
                shared.status.withLock { $0 = .problem(NetworkProblem(number: error)) }
            }
        }
    }

    /// When it returns, nothing goes out any more. That takes up to a fifth of a second.
    public func stop() {
        shared.run.withLock { run in
            guard let old = run else { return }
            old.isClosing.store(true, ordering: .relaxed)
            shared.waker.wake()
            while !old.isFinished.load(ordering: .acquiring) { usleep(500) }
            run = nil
            shared.status.withLock { $0 = .off }
        }
    }

    // MARK: - The thread

    private static let lookAgainAfter = FrameTime.second / 2
    private static let tryAgainAfter = 2 * FrameTime.second
    /// If the computer was busy with something else while a `Sync` went out, nobody knows when that was.
    private static let longestCall: Int64 = 200_000
    private static let atOnce = 1000
    /// So many questions it answers at once. Usually every device asks once per second.
    private static let answerLimit = 200

    /// Two sockets that hear and send. Clocks expect that a message also comes from the port it goes to.
    private struct Line {
        let ears: [GroupSocket]
        private let targets: [sockaddr_in]
        private let ticket: SendPermit.Ticket

        init(
            _ setup: Setup, on interface: UInt32, with ticket: SendPermit.Ticket
        ) throws(GroupSocket.Failure) {
            var ears: [GroupSocket] = []
            do throws(GroupSocket.Failure) {
                for port in setup.ports {
                    let new = try setup.open(setup.group, port)
                    ears.append(new)
                    try new.join(on: interface)
                    try Self.prepare(new.descriptor, setup, interface)
                }
            } catch {
                for ear in ears { ear.close() }
                throw error
            }
            (self.ears, self.ticket) = (ears, ticket)
            targets = setup.ports.map { GroupSocket.address(in_addr(s_addr: setup.group.bigEndian), $0) }
        }

        /// If it is not certain that everything goes out on this interface, and no further, nothing goes out.
        private static func prepare(
            _ descriptor: Int32, _ setup: Setup, _ interface: UInt32
        ) throws(GroupSocket.Failure) {
            let number = Int32(bitPattern: interface)
            var place = ip_mreqn(
                imr_multiaddr: in_addr(s_addr: 0), imr_address: in_addr(s_addr: 0), imr_ifindex: number)
            var size = socklen_t(MemoryLayout<ip_mreqn>.size)
            var (reach, back, one) = (setup.reach, UInt8(1), socklen_t(1))
            // Our own `NetworkClock` must hear it too, so it comes back.
            let works = setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &place, size) == 0
                && setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &reach, 1) == 0
                && setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_LOOP, &back, 1) == 0
            guard works else { throw GroupSocket.Failure(number: errno) }
            // If that does not work, only the priority is missing.
            var urgency = Int32(setup.dscp < 64 ? setup.dscp : 0) << 2
            _ = setsockopt(descriptor, IPPROTO_IP, IP_TOS, &urgency, 4)
            (place, reach) = (ip_mreqn(), 0)
            guard getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &place, &size) == 0,
                  getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &reach, &one) == 0,
                  place.imr_ifindex == number, reach == setup.reach
            else { throw GroupSocket.Failure(number: ENXIO) }
        }

        func close() { for ear in ears { ear.close() } }

        /// 0: it is on its way. Otherwise the number of the system.
        func send(_ bytes: [UInt8], isEvent: Bool) -> Int32 {
            // The cable may have come into another network a moment ago, or the computer was asleep.
            guard ticket.isValid else { return ENETDOWN }
            let which = isEvent ? 0 : 1
            var target = targets[which]
            return withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let count = sendto(ears[which].descriptor, bytes, bytes.count, 0, $0, size)
                    return count == bytes.count ? 0 : errno
                }
            }
        }
    }

    /// The last time of a clock that has led before us.
    private struct Known {
        var clock: ClockEstimator.Clock
        var near: Int64
        var arrival: Int64
    }

    /// What only the thread knows.
    private struct Desk {
        // Where we are.
        var place: SendPlace?
        /// `nil`: it may not lead here.
        var ticket: SendPermit.Ticket?
        var looked: Int64?
        var slept: Int64

        // What is open. All three are there or none.
        var line: Line?
        var election: ClockElection?
        var writer: PTPWriter?
        var problem: NetworkProblem?
        var nextAttempt: Int64 = 0

        // The time.
        /// Reads the clocks of others, to go on with their time if they stop.
        var listener: PTPListener
        var known: Known?
        var time: LeaderTime?
        var nextSync: Int64 = 0
        var nextAnnounce: Int64 = 0
        var syncs = UInt16.random(in: 0 ... .max)
        var announcements = UInt16.random(in: 0 ... .max)

        mutating func close() {
            line?.close()
            (line, election, writer) = (nil, nil, nil)
        }
    }

    private static func lead(_ run: Run, _ setup: Setup, _ shared: Shared) {
        let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
        let details = UnsafeMutableRawBufferPointer.allocate(
            byteCount: GroupSocket.detailsLimit, alignment: 16)
        var desk = Desk(slept: setup.slept(), listener: PTPListener(domain: setup.domain))
        defer {
            desk.close()
            packet.deallocate()
            details.deallocate()
        }
        while !run.isClosing.load(ordering: .relaxed) {
            noticeSleep(&desk, setup)
            lookAround(&desk, setup)
            open(&desk, setup)
            guard desk.line != nil else {
                tell(desk, setup, shared)
                shared.waker.wait(atMost: 200)
                continue
            }
            hear(&desk, setup, packet, details)
            // While it was waiting, somebody may have used the switch, or the computer may have slept.
            guard setup.permit.ticket(for: .clock)?.connection == desk.ticket?.connection,
                  !run.isClosing.load(ordering: .relaxed), !noticeSleep(&desk, setup)
            else { continue }
            desk.election?.look(at: HostClock.now)
            say(&desk, setup)
            tell(desk, setup, shared)
        }
    }

    // MARK: Where are we?

    /// `true`: everything begins anew. Nobody knows where the computer has been in the meantime.
    @discardableResult private static func noticeSleep(_ desk: inout Desk, _ setup: Setup) -> Bool {
        let slept = setup.slept()
        guard slept - desk.slept > FrameTime.second / 2 else { return false }
        // The time of the network has gone on.
        desk.time?.skip(slept - desk.slept)
        (desk.slept, desk.known, desk.looked, desk.place) = (slept, nil, nil, nil)
        startOver(&desk)
        return true
    }

    private static func startOver(_ desk: inout Desk) {
        desk.close()
        (desk.problem, desk.nextAttempt) = (nil, 0)
    }

    private static func lookAround(_ desk: inout Desk, _ setup: Setup) {
        let ticket = setup.permit.ticket(for: .clock)
        if ticket?.connection != desk.ticket?.connection {
            desk.ticket = ticket
            startOver(&desk)
        }
        let now = HostClock.now
        guard desk.looked.map({ now - $0 >= lookAgainAfter }) ?? true else { return }
        desk.looked = now
        // The same name may stand for another adapter now.
        let place = setup.look(setup.interface)
        guard place != desk.place else { return }
        desk.place = place
        startOver(&desk)
    }

    private static func open(_ desk: inout Desk, _ setup: Setup) {
        let now = HostClock.now
        guard desk.line == nil, now >= desk.nextAttempt, let ticket = desk.ticket, let place = desk.place
        else { return }
        desk.nextAttempt = now + tryAgainAfter
        do throws(GroupSocket.Failure) {
            desk.line = try Line(setup, on: place.interface, with: ticket)
        } catch { return desk.problem = NetworkProblem(sending: error.number) }
        // Without a hardware address any name will do, as long as nobody else has it.
        let identity = setup.identity ?? place.hardwareAddress.flatMap(Self.identity)
            ?? .random(in: 1 ..< .max)
        desk.problem = nil
        desk.writer = PTPWriter(identity: identity, domain: setup.domain)
        desk.election = ClockElection(
            identity: identity, domain: setup.domain,
            listenFor: setup.listenFor + Int64.random(in: 0...setup.listenLonger),
            introduceFor: setup.introduceFor, now: now)
        (desk.nextSync, desk.nextAnnounce) = (0, 0)
    }

    /// The name of a clock has eight bytes, a hardware address only six. The two in the middle are always the
    /// same.
    static func identity(_ address: MACAddress) -> UInt64? {
        let bytes = address.text.split(separator: "-").compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6 else { return nil }
        return (bytes[..<3] + [0xFF, 0xFE] + bytes[3...]).reduce(0) { $0 << 8 | UInt64($1) }
    }

    // MARK: Hearing

    private static func hear(
        _ desk: inout Desk, _ setup: Setup, _ packet: UnsafeMutableRawBufferPointer,
        _ details: UnsafeMutableRawBufferPointer
    ) {
        guard let line = desk.line, let writer = desk.writer else { return }
        var wait = 100 * FrameTime.millisecond
        if desk.election?.state == .leading { wait = min(wait, max(0, desk.nextSync - HostClock.now)) }
        var events = line.ears.map { pollfd(fd: $0.descriptor, events: Int16(POLLIN), revents: 0) }
        // Rounded up. Otherwise it would come back again and again shortly before it is time.
        let milliseconds = (wait + FrameTime.millisecond - 1) / FrameTime.millisecond
        poll(&events, nfds_t(events.count), Int32(milliseconds))
        var answers = 0
        for ear in line.ears {
            reading: for _ in 0..<atOnce {
                switch ear.read(packet, details: details) {
                case .nothing: break reading
                case .foreign: continue
                case .broken(let number):
                    desk.close()
                    return desk.problem = NetworkProblem(number: number)
                case .packet(let length, _, let arrival):
                    let bytes = UnsafeRawBufferPointer(rebasing: packet[..<length])
                    if let message = PTPMessage(bytes) {
                        guard message.sender != writer.sender else { continue }
                        desk.election?.hear(message, at: arrival)
                        desk.listener.take(bytes, arrival: arrival)
                        if desk.election?.state == .following { remember(message, arrival, &desk) }
                    } else if let question = PTPWriter.Question(bytes), question.domain == setup.domain,
                              desk.election?.state == .leading, answers < answerLimit, let time = desk.time {
                        answers += 1
                        let answer = writer.answer(to: question, received: time.time(at: arrival))
                        _ = line.send(answer, isEvent: false)
                    }
                }
            }
        }
    }

    private static func remember(_ message: PTPMessage, _ arrival: Int64, _ desk: inout Desk) {
        let sent: Int64? = switch message.content {
        case .sync(let time): time
        case .followUp(let time): time
        case .announce: nil
        }
        // From now on, the time of the other one is the time of this network, not ours.
        guard let sent, let followed = desk.listener.followed(at: arrival),
              LeaderTime(continuing: followed.clock, near: sent, at: arrival, now: arrival) != nil
        else { return }
        desk.known = Known(clock: followed.clock, near: sent, arrival: arrival)
        desk.time = nil
    }

    // MARK: Leading

    private static func say(_ desk: inout Desk, _ setup: Setup) {
        guard let line = desk.line, let writer = desk.writer, let state = desk.election?.state else { return }
        switch state {
        case .listening, .following: return
        case .introducing, .leading: break
        }
        var now = HostClock.now
        if now >= desk.nextAnnounce {
            let pause = PTPWriter.announceInterval
            desk.nextAnnounce = max(desk.nextAnnounce + pause, now + pause / 2)
            desk.announcements &+= 1
            guard isFine(line.send(writer.announce(desk.announcements), isEvent: false), &desk)
            else { return }
        }
        guard state == .leading, now >= desk.nextSync else { return }
        desk.nextSync = max(desk.nextSync + PTPWriter.syncInterval, now + PTPWriter.syncInterval / 2)
        var time = desk.time ?? desk.known.flatMap {
            LeaderTime(continuing: $0.clock, near: $0.near, at: $0.arrival, now: now)
        } ?? LeaderTime(at: now, showing: setup.timeOfDay() + 37 * FrameTime.second)
        time.advance(to: now, aim: setup.pace?.speed ?? 0)
        desk.time = time
        setup.showTime?(time)
        desk.syncs &+= 1
        now = HostClock.now
        guard isFine(line.send(writer.sync(desk.syncs, at: time.time(at: now)), isEvent: true), &desk)
        else { return }
        let sent = HostClock.now
        guard sent - now <= longestCall else { return }
        _ = line.send(writer.followUp(desk.syncs, sent: time.time(at: sent)), isEvent: false)
    }

    /// A moment without room in the system is no failure. After anything else it opens everything anew, and
    /// listens.
    private static func isFine(_ error: Int32, _ desk: inout Desk) -> Bool {
        guard ![0, ENOBUFS, EAGAIN].contains(error) else { return true }
        desk.close()
        (desk.problem, desk.nextAttempt) = (NetworkProblem(sending: error), HostClock.now + tryAgainAfter)
        return false
    }

    private static func tell(_ desk: Desk, _ setup: Setup, _ shared: Shared) {
        let now = HostClock.now
        func left(_ until: Int64) -> Int {
            max(0, Int((until - now + FrameTime.second - 1) / FrameTime.second))
        }
        func name(_ identity: UInt64) -> PTPClock? { PTPClock(identity: identity, domain: setup.domain) }
        let status: Status? = switch desk.election?.state {
        case nil: nil
        case .listening(let until): .listening(secondsLeft: left(until + setup.introduceFor))
        case .introducing(let until): .listening(secondsLeft: left(until))
        case .following: .following(desk.election?.other.flatMap { name($0.identity) })
        case .leading: name(desk.writer?.sender.clock ?? 0).map(Status.leading)
        }
        let first = Status.listening(secondsLeft: left(now + setup.listenFor + setup.introduceFor))
        let new = desk.ticket == nil ? .off : desk.problem.map(Status.problem) ?? status ?? first
        shared.status.withLock { $0 = new }
    }
}
