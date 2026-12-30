// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Sending, as long as it runs. Two threads share the work:
/// - `keepTime` has real-time priority and brings the packets on their way, every millisecond.
/// - `maintain` listens before that, announces, withdraws, and takes care of the interface.
///
/// Nothing in here puts a packet on the network. Only `SendSocket` can do that.
final class Transmission: Sendable {
    typealias Open =
        @Sendable (
            _ target: SendTarget, _ place: SendPlace, _ dscp: UInt8, _ ticket: SendPermit.Ticket
        ) throws(GroupSocket.Failure) -> SendSocket

    /// What is usual. Only tests change more than the first four.
    struct Setup: Sendable {
        var interface: String
        /// Whether anything may go out where we are.
        var permit: SendPermit
        var dscp: UInt8 = 34
        var showsHardwareAddress = true
        /// `nil`: we always set the pace ourselves.
        var clock: NetworkClock?
        /// As long as there is no such clock, it runs as fast as this.
        var pace: (any PaceSource)?
        /// At least ten seconds (SPEC section 3).
        var listenFor = 12 * FrameTime.second
        /// If somebody else was there, it listens again after this time.
        var listenAgainAfter = 30 * FrameTime.second
        /// It must have followed a network clock for so long before it says so. If it still names another
        /// one, it says so at once.
        var namesClockAfter = 2 * FrameTime.second
        /// If the clock stops, it is often back at once. Until then every change would only disturb others.
        var namesLostClockFor = 10 * FrameTime.second
        var announcementPort = SendTarget.announcementPort
        var look: @Sendable (_ interface: String) -> SendPlace? = SendPlace.now
        var isWiFi: @Sendable (_ interface: String) -> Bool = SendPlace.isWiFi
        var hear: Reception.Open = Reception.openSocket
        var open: Open = Transmission.openSocket
        /// How long until the next announcement. How many there are on the network, and how long this one is.
        var pause: @Sendable (_ announcements: Int, _ bytes: Int) -> Int64 = { announcements, bytes in
            var random = SystemRandomNumberGenerator()
            return OwnAnnouncement.pause(announcements: announcements, bytes: bytes, using: &random)
        }
        var secondsSince1900: @Sendable () -> UInt64 = { UInt64(max(0, time(nil))) + 2_208_988_800 }
    }

    /// What the real-time thread has to know. A stream without a socket is not in here.
    private struct Slot: Sendable {
        var stream: OutgoingStream?
        var socket: SendSocket?
    }

    private static let lookAgainAfter = FrameTime.second / 2
    /// It takes the system several milliseconds to say whether something is Wi-Fi. So it is asked whenever
    /// anything about the interface has changed, and otherwise only this often.
    private static let askForWiFiAfter = 5 * FrameTime.second
    private static let tryAgainAfter = 2 * FrameTime.second
    private static let deletions = 3
    /// A computer that is only a little late is not stuck.
    private static let stallFrom = 5 * FrameTime.millisecond
    private static let atOnce = 1000

    /// By `id`, for all senders in this program. So a version never falls back, even if somebody turns back
    /// the clock of the computer (SPEC section 4).
    private static let versions = Mutex<[UInt64: UInt64]>([:])

    private let setup: Setup
    /// All that somebody wants to be sent, and those that are just ending. The newest is the last one.
    private let streams = Mutex<[OutgoingStream]>([])
    /// Why nothing can go out at all.
    private let problem = Mutex<NetworkProblem?>(nil)
    private let slots = Mutex(Array(repeating: Slot(), count: StreamSender.limit))
    /// Goes up whenever `slots` changes, and this is how far the real-time thread is.
    private let version = Atomic(0)
    private let versionTaken = Atomic(0)
    private let isStopping = Atomic(false)
    /// Everything has faded out and is withdrawn.
    private let isClosing = Atomic(false)
    /// The real-time thread is gone, or never came.
    private let isFinished = Atomic(false)
    private let waker = Waker()
    /// Wakes the real-time thread, if it has nothing to send.
    private let alarm = Waker()
    /// Which clock sets the pace, as a number of `NetworkClock.name(_:)`. 0: we do. Below zero: that one did,
    /// and it goes on at its last speed.
    private let pace = Atomic(0)
    private let firstTimestamp = UInt32.random(in: 0 ... .max)

    init(_ setup: Setup) { self.setup = setup }

    @Sendable static func openSocket(
        _ target: SendTarget, _ place: SendPlace, _ dscp: UInt8, _ ticket: SendPermit.Ticket
    ) throws(GroupSocket.Failure) -> SendSocket {
        try SendSocket(to: target, at: place, dscp: dscp, with: ticket)
    }

    /// Nobody may call a source while somebody else still does. So it begins when `previous` has finished.
    func start(after previous: Transmission?) {
        // Both threads hold on to this object until they are done.
        let error = startThread("Tonewire announce") {
            previous?.waitUntilFinished()
            let error = startThread("Tonewire packets", isRealTime: true) { self.keepTime() }
            guard error == 0 else { return self.fail(error) }
            self.maintain()
        }
        if error != 0 { fail(error) }
    }

    func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
        let new = OutgoingStream(stream, from: source)
        let works = streams.withLock { streams in
            guard streams.count(where: { !$0.isOver && $0.stream.id != stream.id }) < StreamSender.limit
            else { return false }
            for old in streams where old.stream.id == stream.id { old.end() }
            streams.append(new)
            return true
        }
        waker.wake()
        return works
    }

    func end(_ id: UInt64) {
        streams.withLock { for stream in $0 where stream.stream.id == id { stream.end() } }
        waker.wake()
    }

    func stop() {
        isStopping.store(true, ordering: .relaxed)
        streams.withLock { for stream in $0 { stream.end() } }
        waker.wake()
    }

    /// Copied while it is locked. Otherwise the thread sanitizer takes the shared memory of the array for a
    /// mistake.
    private var allStreams: [OutgoingStream] { streams.withLock { $0.map(\.self) } }

    private func fail(_ number: Int32) {
        problem.withLock { $0 = NetworkProblem(number: number) }
        finish()
    }

    private func finish() { isFinished.store(true, ordering: .releasing) }

    private func waitUntilFinished() {
        while !isFinished.load(ordering: .acquiring) { usleep(500) }
    }

    // MARK: - The real-time thread

    private func keepTime() {
        defer {
            finish()
            waker.wake()
        }
        var here = Array(repeating: Slot(), count: StreamSender.limit)
        var taken = 0
        // It runs on while nothing goes out. So the timestamps fit the pause, and the SSRC may stay.
        var clock = SendClock(time: HostClock.now, timestamp: firstTimestamp)
        var isRunning = false
        /// How late the last packet was.
        var lastDelay: Int64 = 0
        func goOn() {
            let reading = setup.clock?.reading(at: HostClock.now)
            clock.advance(
                following: reading?.clock, isFresh: reading?.isFresh == true, pace: setup.pace?.speed)
            switch clock.source {
            case .own: pace.store(0, ordering: .relaxed)
            // As long as it still has to jump, it does not follow yet.
            case .stream: if !clock.wantsToJump { pace.store(reading?.name ?? 0, ordering: .relaxed) }
            // After a pause nobody else remembers which clock that was.
            case .streamLost: pace.store(-(reading?.name ?? 0), ordering: .relaxed)
            }
        }
        while !isClosing.load(ordering: .relaxed) {
            let new = version.load(ordering: .acquiring)
            // What it lets go of here, the other thread still holds until it sees `versionTaken`. So this
            // thread never frees anything. If the other one is busy with it right now, it will be here again.
            if new != taken, adopt(&here) {
                taken = new
                versionTaken.store(new, ordering: .releasing)
            }
            guard here.indices.contains(where: { here[$0].stream?.isActive == true }) else {
                isRunning = false
                pace.store(0, ordering: .relaxed)
                alarm.wait(atMost: 100)
                continue
            }
            if !isRunning {
                // Nothing is late after a pause. It goes on from now, and asks the other clock at least once:
                // what it knew before the pause is worth nothing any more. Nobody hears anything yet, so it
                // can jump at once.
                (isRunning, lastDelay) = (true, 0)
                let now = HostClock.now
                _ = clock.catchUp(to: now)
                repeat { goOn() } while clock.time < Double(now)
                clock.jump()
            }
            let due = Int64(clock.time)
            mach_wait_until(HostClock.ticks(at: clock.turn))
            // If the computer was stuck, everything goes out late. Only if that was for long, what is missing
            // is left out. Both must show.
            let now = HostClock.now
            let leftOut = clock.catchUp(to: now)
            let isStuck = leftOut > 0
            // As long as it makes up for something, every packet is a little less late than the one before.
            let isNewStall = now - due > lastDelay + Self.stallFrom
            lastDelay = isStuck ? 0 : max(0, now - due)
            // Only the timestamps jump, not the sound. But whoever listens starts anew there, so it must be
            // silent.
            let isJumping = clock.wantsToJump
            var isSilent = true
            for slot in here.indices {
                guard let stream = here[slot].stream, let socket = here[slot].socket, stream.isActive
                else { continue }
                if now - due > Self.stallFrom {
                    stream.noteStall(now - due, isNew: isNewStall, leftOut: leftOut)
                }
                if isStuck {
                    stream.rest()
                } else if stream.step.load(ordering: .relaxed) == .sending || !stream.isSilent {
                    let isOpen = stream.step.load(ordering: .relaxed) == .sending && !isJumping
                    stream.deliver(timestamp: clock.timestamp, due: due, isOpen: isOpen, over: socket)
                } else {
                    stream.step.store(.done, ordering: .relaxed)
                    waker.wake()
                    continue
                }
                if !stream.isSilent { isSilent = false }
                stream.lateness.max(HostClock.now - due, ordering: .relaxed)
            }
            if isStuck { continue }
            if isJumping, isSilent { clock.jump() }
            goOn()
        }
    }

    private func adopt(_ here: inout [Slot]) -> Bool {
        slots.withLockIfAvailable { new -> Bool in
            for slot in here.indices { here[slot] = new[slot] }
            return true
        } ?? false
    }

    // MARK: - The other thread

    /// A stream and what belongs to it here.
    private struct Line {
        var stream: OutgoingStream
        /// Listens whether somebody else sends there.
        var ear: GroupSocket?
        var listeningSince: Int64 = 0
        var nextAttempt: Int64 = 0
        /// It has listened for long enough, and nobody else is there right now.
        var isFree = false
        /// Our address when nobody else was there. Only with that address it may send.
        var freeAt: UInt32?
        var socket: SendSocket?
        /// Since when nothing gets out through the socket.
        var failingSince: Int64?
        var announcement: OwnAnnouncement?
        var nextAnnouncement: Int64 = 0

        func isStep(_ step: OutgoingStream.Step) -> Bool { stream.step.load(ordering: .relaxed) == step }
    }

    /// What only this thread knows.
    private struct Desk {
        var lines: [Line] = []
        /// `nil`: nothing may go out where we are.
        var ticket: SendPermit.Ticket?
        var looked: Int64?
        var askedForWiFi: Int64 = 0
        var isWiFi = false
        var place: SendPlace?
        /// Our address, if we may send here at all.
        var address: UInt32?
        /// Hears all announcements, to know who else is there and how many there are.
        var ear: GroupSocket?
        var earSince: Int64 = 0
        var nextEar: Int64 = 0
        var others = AnnouncementList()
        /// The network clock that our announcements name.
        var clock: PTPClock?
        /// The one that is followed now, as in `pace`, and since when.
        var pace = 0
        var paceSince: Int64 = 0
        var followedLast: Int64 = 0
        /// Our own announcements go out here.
        var outlet: SendSocket?
    }

    private func maintain() {
        var desk = Desk()
        let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
        let details = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.detailsLimit, alignment: 16)
        defer {
            packet.deallocate()
            details.deallocate()
        }
        while true {
            let now = HostClock.now
            for stream in allStreams where !desk.lines.contains(where: { $0.stream === stream }) {
                desk.lines.append(Line(stream: stream))
            }
            askForPermission(&desk)
            lookAround(&desk, at: now)
            openEars(&desk, at: now)
            listen(&desk, packet, details)
            openSockets(&desk, at: now)
            chooseClockName(&desk, at: now)
            announce(&desk, at: now)
            removeFinished(&desk)
            sayNothingMore(&desk)
            if isStopping.load(ordering: .relaxed), streams.withLock(\.isEmpty) { break }
            waker.wait(atMost: 100)
        }
        desk.ear?.close()
        desk.outlet?.close()
        isClosing.store(true, ordering: .relaxed)
        alarm.wake()
        while !isFinished.load(ordering: .acquiring) { waker.wait(atMost: 100) }
    }

    /// Tells the real-time thread what it should send from now on, and waits until it knows. After that it no
    /// longer uses anything that is not in `lines`, or that has no socket there.
    private func publish(_ lines: [Line]) {
        slots.withLock { slots in
            for slot in slots.indices { slots[slot] = Slot() }
            for (slot, line) in lines.filter({ $0.socket != nil }).enumerated() {
                slots[slot] = Slot(stream: line.stream, socket: line.socket)
            }
        }
        version.add(1, ordering: .releasing)
        alarm.wake()
        let latest = version.load(ordering: .relaxed)
        while versionTaken.load(ordering: .acquiring) != latest, !isFinished.load(ordering: .acquiring) {
            usleep(500)
        }
    }

    /// Closes what is open in `old`, as soon as nobody uses it any more.
    private func close(_ old: [Line], thenOpen lines: [Line]) {
        let sockets = old.filter { $0.socket != nil }
        if !sockets.isEmpty { publish(lines) }
        for line in sockets {
            line.socket?.close()
            // Now it belongs to nobody. When it goes on, it begins from silence.
            line.stream.rest()
        }
        for line in old { line.ear?.close() }
    }

    // MARK: May it?

    private func askForPermission(_ desk: inout Desk) {
        let new = setup.permit.ticket(for: .sound)
        guard new?.connection != desk.ticket?.connection else { return }
        let old = desk.ticket
        desk.ticket = new
        // Until now nothing was open, so there is nothing to end either.
        guard let old else { return }
        // Somebody does not want it here any more. Then it fades out and says goodbye. But if this is another
        // network, everything stops at once, and nobody here has ever heard of us.
        beginAnew(&desk, saysGoodbye: new == nil && old.isValid)
    }

    /// All streams listen again before they send, as soon as they may.
    private func beginAnew(_ desk: inout Desk, saysGoodbye: Bool) {
        let old = desk.lines
        streams.withLock { streams in
            for i in desk.lines.indices {
                let stream = desk.lines[i].stream
                guard !stream.isOver, !desk.lines[i].isStep(.notAllowed) else { continue }
                let new = OutgoingStream(stream.stream, from: stream.source)
                if saysGoodbye, desk.lines[i].socket != nil {
                    // This line stays until it is silent. The new one comes with the next round.
                    stream.end()
                    streams.append(new)
                } else {
                    desk.lines[i] = Line(stream: new)
                    if let place = streams.firstIndex(where: { $0 === stream }) { streams[place] = new }
                }
            }
        }
        let gone = old.filter { line in !desk.lines.contains { $0.stream === line.stream } }
        if !gone.isEmpty { close(gone, thenOpen: desk.lines) }
        guard !saysGoodbye else { return }
        desk.outlet?.close()
        desk.outlet = nil
    }

    /// The last goodbye has gone out. In another network the socket for announcements would be the wrong one.
    private func sayNothingMore(_ desk: inout Desk) {
        guard desk.ticket == nil, desk.outlet != nil,
              !desk.lines.contains(where: { $0.isStep(.ending) || $0.isStep(.done) })
        else { return }
        desk.outlet?.close()
        desk.outlet = nil
    }

    // MARK: The interface

    private func lookAround(_ desk: inout Desk, at now: Int64) {
        guard !desk.lines.isEmpty, desk.looked.map({ now - $0 >= Self.lookAgainAfter }) ?? true else { return }
        let place = setup.look(setup.interface)
        // The same name may stand for another adapter now.
        if desk.looked == nil || place != desk.place || now - desk.askedForWiFi >= Self.askForWiFiAfter {
            desk.askedForWiFi = now
            let isWiFi = place != nil && setup.isWiFi(setup.interface)
            if desk.looked == nil || place != desk.place || isWiFi != desk.isWiFi {
                (desk.place, desk.isWiFi) = (place, isWiFi)
                move(&desk)
            }
        }
        desk.looked = now
    }

    /// Something about the interface has changed: the cable is gone or back, or it is another network.
    private func move(_ desk: inout Desk) {
        let problem: NetworkProblem? = desk.place == nil ? .noInterface
            : desk.isWiFi ? .wiFi : desk.place?.address == nil ? .noAddress : nil
        desk.address = problem == nil ? desk.place?.address : nil
        self.problem.withLock { $0 = problem }
        // Everything that was open belongs to the place before. Who was still listening begins again.
        let old = desk.lines
        for i in desk.lines.indices {
            (desk.lines[i].ear, desk.lines[i].socket) = (nil, nil)
            (desk.lines[i].nextAttempt, desk.lines[i].nextAnnouncement) = (0, 0)
            // Perhaps this is another network. There nobody knows whether it is still taken.
            desk.lines[i].stream.listenAgain()
        }
        close(old, thenOpen: desk.lines)
        desk.ear?.close()
        desk.outlet?.close()
        (desk.ear, desk.outlet, desk.nextEar, desk.others) = (nil, nil, 0, AnnouncementList())
        guard let address = desk.address else { return }
        // With the same address as before, the cable was only out for a moment, and it goes on. With another
        // one we are in another network, and nobody knows whether the address is free there. So it begins
        // anew, with another SSRC. In the old network we can no longer withdraw it, and here nobody has seen
        // it.
        streams.withLock { streams in
            for i in desk.lines.indices {
                guard let freeAt = desk.lines[i].freeAt, freeAt != address else { continue }
                let old = desk.lines[i].stream
                guard desk.lines[i].isStep(.sending) else {
                    desk.lines[i].announcement = nil
                    continue
                }
                let new = OutgoingStream(old.stream, from: old.source)
                desk.lines[i] = Line(stream: new)
                if let place = streams.firstIndex(where: { $0 === old }) { streams[place] = new }
            }
        }
    }

    // MARK: Is somebody else there?

    private func openEars(_ desk: inout Desk, at now: Int64) {
        // Until somebody allows it, there is no reason to listen whether the address is free.
        guard desk.ticket != nil, let interface = desk.place?.interface, desk.address != nil else { return }
        func open(_ target: SendTarget) throws(GroupSocket.Failure) -> GroupSocket {
            let new = try setup.hear(target.group, target.port)
            do throws(GroupSocket.Failure) {
                try new.join(on: interface)
            } catch {
                new.close()
                throw error
            }
            return new
        }
        for i in desk.lines.indices {
            let stream = desk.lines[i].stream
            // Perhaps nobody sits in front of it. So when the other one has gone, it begins by itself, but as
            // always only after listening.
            let takenFor = now - stream.takenSince.load(ordering: .relaxed)
            if takenFor >= setup.listenAgainAfter { stream.listenAgain() }
            guard desk.lines[i].isStep(.listening), let target = stream.stream.target else {
                desk.lines[i].ear?.close()
                desk.lines[i].ear = nil
                continue
            }
            guard desk.lines[i].ear == nil, now >= desk.lines[i].nextAttempt else { continue }
            do throws(GroupSocket.Failure) {
                desk.lines[i].ear = try open(target)
                desk.lines[i].listeningSince = now
                stream.error.store(0, ordering: .relaxed)
                // Perhaps the network no longer knows that we want to hear announcements. So we tell it
                // again.
                if let ear = desk.ear {
                    ear.leave(interface)
                    do throws(GroupSocket.Failure) { try ear.join(on: interface) } catch {
                        ear.close()
                        desk.ear = nil
                    }
                }
            } catch {
                stream.error.store(error.number, ordering: .relaxed)
                desk.lines[i].nextAttempt = now + Self.tryAgainAfter
            }
        }
        guard !desk.lines.isEmpty else {
            desk.ear?.close()
            (desk.ear, desk.others) = (nil, AnnouncementList())
            return
        }
        guard desk.ear == nil, now >= desk.nextEar else { return }
        do throws(GroupSocket.Failure) {
            desk.ear = try open(SendTarget(announcementsTo: setup.announcementPort))
            desk.earSince = now
            report(0, toListenersOf: desk)
        } catch {
            desk.nextEar = now + Self.tryAgainAfter
            report(error.number, toListenersOf: desk)
        }
    }

    /// Whoever cannot hear the announcements does not know whether the address is free. So nobody begins
    /// then. Those that do not hear their own address either have already said why.
    private func report(_ number: Int32, toListenersOf desk: Desk) {
        for line in desk.lines where line.isStep(.listening) && line.ear != nil {
            line.stream.error.store(number, ordering: .relaxed)
        }
    }

    private func listen(
        _ desk: inout Desk, _ packet: UnsafeMutableRawBufferPointer, _ details: UnsafeMutableRawBufferPointer
    ) {
        guard let address = desk.address else { return }
        let now = HostClock.now
        for i in desk.lines.indices {
            desk.lines[i].isFree = false
            guard let ear = desk.lines[i].ear else { continue }
            let stream = desk.lines[i].stream
            let outcome = readAll(ear, packet, details) { bytes, source in
                // Our own stream from a moment ago does not count, perhaps it is still fading out.
                let isOurs = source == address && RTPPacket(bytes).map { $0.ssrc & 0xFFFF_FF00 }
                    == OwnAnnouncement.ssrcBase(for: stream.stream.id)
                if !isOurs, desk.lines[i].isStep(.listening) { stream.finishListening(.taken, takenBy: source) }
            }
            if case .broken(let number) = outcome {
                ear.close()
                (desk.lines[i].ear, desk.lines[i].nextAttempt) = (nil, now + Self.tryAgainAfter)
                stream.error.store(number, ordering: .relaxed)
            }
        }
        guard let ear = desk.ear else { return }
        var others = desk.others
        let outcome = readAll(ear, packet, details) { bytes, _ in
            guard let new = Announcement(bytes) else { return }
            others.take(new, at: now)
            for heard in new.streams {
                for line in desk.lines where line.isStep(.listening) {
                    // The same address alone is not enough: another program on this computer has it too.
                    let isOurs = new.source == address
                        && new.session == OwnAnnouncement.session(for: line.stream.stream.id)
                    guard !isOurs, IPv4.number(heard.group) == line.stream.stream.target?.group else { continue }
                    line.stream.finishListening(.taken, takenBy: new.source)
                }
            }
        }
        desk.others = others
        switch outcome {
        case .empty: break
        // What we have not read yet may be exactly what matters.
        case .more: return
        case .broken(let number):
            ear.close()
            (desk.ear, desk.nextEar) = (nil, now + Self.tryAgainAfter)
            return report(number, toListenersOf: desk)
        }
        for i in desk.lines.indices where desk.lines[i].isStep(.listening) && desk.lines[i].ear != nil {
            desk.lines[i].isFree = now - max(desk.lines[i].listeningSince, desk.earSince) >= setup.listenFor
        }
    }

    private enum Outcome {
        case empty, more
        /// With the number of the system.
        case broken(Int32)
    }

    /// Reads everything that is there, but not endlessly, even if somebody floods the network.
    private func readAll(
        _ socket: GroupSocket, _ packet: UnsafeMutableRawBufferPointer, _ details: UnsafeMutableRawBufferPointer,
        _ take: (UnsafeRawBufferPointer, _ source: UInt32) -> Void
    ) -> Outcome {
        for _ in 0..<Self.atOnce {
            switch socket.read(packet, details: details) {
            case .nothing: return .empty
            case .foreign: continue
            case .packet(let length, let source, _):
                take(UnsafeRawBufferPointer(rebasing: packet[..<length]), source)
            case .broken(let number): return .broken(number)
            }
        }
        return .more
    }

    // MARK: Sending

    /// A moment without room in the system is no failure.
    private static func isFailure(_ number: Int32) -> Bool { ![0, ENOBUFS, EAGAIN].contains(number) }

    private func openSockets(_ desk: inout Desk, at now: Int64) {
        guard let ticket = desk.ticket, let place = desk.place, let address = desk.address else { return }
        var old: [Line] = []
        var hasNew = false
        for i in desk.lines.indices {
            let line = desk.lines[i]
            let isFailing = line.socket != nil && Self.isFailure(line.stream.error.load(ordering: .relaxed))
            desk.lines[i].failingSince = isFailing ? line.failingSince ?? now : nil
            if line.socket != nil {
                // It may never recover, for example if the adapter was out for a very short time.
                guard isFailing, let since = line.failingSince, now - since >= Self.tryAgainAfter else { continue }
                old.append(line)
                (desk.lines[i].socket, desk.lines[i].failingSince) = (nil, nil)
            }
            // Until it has a socket, it goes on listening.
            guard line.isStep(.sending) && line.freeAt == address || line.isStep(.listening) && line.isFree,
                  now >= line.nextAttempt, let target = line.stream.stream.target,
                  desk.lines.count(where: { $0.socket != nil }) < StreamSender.limit
            else { continue }
            do throws(GroupSocket.Failure) {
                desk.lines[i].socket = try setup.open(target, place, setup.dscp, ticket)
                desk.lines[i].freeAt = address
                line.stream.finishListening(.sending)
                hasNew = true
            } catch {
                line.stream.error.store(error.number, ordering: .relaxed)
                desk.lines[i].nextAttempt = now + Self.tryAgainAfter
            }
        }
        // First without them, so that it is certain that nobody uses the old ones any more.
        close(old, thenOpen: desk.lines.filter { line in !old.contains { $0.stream === line.stream } })
        if hasNew || !old.isEmpty { publish(desk.lines) }
    }

    /// Others must only read the name of a clock that we follow (SPEC section 4), and a change should be
    /// worth it.
    private func chooseClockName(_ desk: inout Desk, at now: Int64) {
        let pace = pace.load(ordering: .relaxed)
        if pace != desk.pace { (desk.pace, desk.paceSince) = (pace, now) }
        var clock = desk.clock
        if pace > 0 {
            desk.followedLast = now
            let isSteady = now - desk.paceSince >= setup.namesClockAfter
            if isSteady || clock != nil { clock = setup.clock?.name(pace) }
        } else if now - desk.followedLast >= setup.namesLostClockFor {
            clock = nil
        }
        guard clock != desk.clock else { return }
        desk.clock = clock
        for i in desk.lines.indices { desk.lines[i].nextAnnouncement = now }
    }

    private func announce(_ desk: inout Desk, at now: Int64) {
        guard let place = desk.place, let address = desk.address else { return }
        for i in desk.lines.indices {
            let line = desk.lines[i]
            guard line.isStep(.sending), line.socket != nil, now >= line.nextAnnouncement,
                  let new = announcement(for: line, from: address, place.hardwareAddress, desk.clock)
            else { continue }
            desk.lines[i].announcement = new
            line.stream.announcement.withLock { $0 = new }
            let bytes = new.packet(deletion: false)
            let error = tell(&desk, bytes)
            line.stream.announcementError.store(error, ordering: .relaxed)
            // Ours come back to us, but the first ones may not have been read yet.
            let ours = desk.lines.count { $0.announcement != nil }
            let all = max(ours, desk.others.list(at: now).count)
            let pause = error == 0 ? setup.pause(all, bytes.count) : Self.tryAgainAfter
            desk.lines[i].nextAnnouncement = now + pause
        }
    }

    /// The same as the last time, or one with a higher version if anything in it has changed.
    private func announcement(
        for line: Line, from address: UInt32, _ hardwareAddress: MACAddress?, _ networkClock: PTPClock?
    ) -> OwnAnnouncement? {
        let stream = line.stream.stream
        guard let target = stream.target else { return nil }
        let clock = networkClock.map(OwnClock.following)
            ?? .free(port: setup.showsHardwareAddress ? hardwareAddress : nil)
        func new(_ version: UInt64) -> OwnAnnouncement? {
            OwnAnnouncement(
                id: stream.id, name: stream.name, target: target, source: address, format: stream.format,
                channels: stream.channels, clock: clock, version: version)
        }
        if let last = line.announcement, new(last.version) == last { return last }
        return new(Self.versions.withLock { versions in
            let last = max(versions[stream.id] ?? 0, stream.lastVersion)
            let next = max(setup.secondsSince1900(), last == .max ? last : last + 1)
            versions[stream.id] = next
            return next
        })
    }

    private func tell(_ desk: inout Desk, _ bytes: [UInt8]) -> Int32 {
        guard let place = desk.place, desk.address != nil else { return ENETDOWN }
        if desk.outlet == nil {
            guard let ticket = desk.ticket else { return ENETDOWN }
            do throws(GroupSocket.Failure) {
                let target = SendTarget(announcementsTo: setup.announcementPort)
                desk.outlet = try setup.open(target, place, setup.dscp, ticket)
            } catch { return error.number }
        }
        let error = bytes.withUnsafeBytes { desk.outlet?.transmit($0) } ?? 0
        if Self.isFailure(error) {
            desk.outlet?.close()
            desk.outlet = nil
        }
        return error
    }

    private func removeFinished(_ desk: inout Desk) {
        // Without a socket nobody fades it out any more, so it is done. Otherwise it would go on as soon as
        // the cable is back.
        for line in desk.lines where line.isStep(.ending) && line.socket == nil {
            line.stream.step.store(.done, ordering: .relaxed)
        }
        // If all of them end, then together. A program that quits soon has withdrawn every stream at least
        // once.
        if isStopping.load(ordering: .relaxed), desk.lines.contains(where: { $0.isStep(.ending) }) { return }
        let finished = desk.lines.filter { $0.isStep(.done) }
        guard !finished.isEmpty else { return }
        desk.lines.removeAll { line in finished.contains { $0.stream === line.stream } }
        streams.withLock { $0.removeAll { stream in finished.contains { $0.stream === stream } } }
        close(finished, thenOpen: desk.lines)
        // In turns, so that all of them are there in the first round.
        let announced = finished.compactMap(\.announcement).map { $0.packet(deletion: true) }
        guard !announced.isEmpty, desk.address != nil else { return }
        for _ in 0..<Self.deletions {
            for bytes in announced { _ = tell(&desk, bytes) }
            usleep(20_000)
        }
    }

    // MARK: - Reading it off

    /// By `id`. If one is just ending and the same begins again, the new one counts.
    var status: [UInt64: SendingStatus] {
        let all = allStreams.filter { !$0.isOver }
        return Dictionary(all.map { ($0.stream.id, status(of: $0)) }) { _, newer in newer }
    }

    private func status(of stream: OutgoingStream) -> SendingStatus {
        let error = stream.announcementError.load(ordering: .relaxed)
        return SendingStatus(
            state: state(of: stream), lateness: stream.lateness.exchange(0, ordering: .relaxed),
            announcement: stream.announcement.withLock(\.self),
            announcementProblem: Self.isFailure(error) ? NetworkProblem(sending: error) : nil,
            pace: stream.isActive ? sendingPace : .own, gaps: stream.gaps,
            packets: stream.packets.load(ordering: .relaxed))
    }

    private var sendingPace: SendingPace {
        let pace = pace.load(ordering: .relaxed)
        guard pace != 0, let clock = setup.clock?.name(abs(pace)) else { return .own }
        return pace > 0 ? .network(clock) : .networkLost(clock)
    }

    private func state(of stream: OutgoingStream) -> SendingState {
        let step = stream.step.load(ordering: .acquiring)
        if step == .notAllowed { return .targetNotAllowed }
        if setup.permit.ticket(for: .sound) == nil { return .notAllowed }
        // As long as it only listens whether that is still so, nothing has changed.
        let wasTaken = stream.takenSince.load(ordering: .relaxed) != OutgoingStream.never
        if step == .taken || step == .listening && wasTaken {
            return .taken(by: stream.takenBy.load(ordering: .relaxed))
        }
        if let problem = problem.withLock(\.self) { return .problem(problem) }
        let error = stream.error.load(ordering: .relaxed)
        if Self.isFailure(error) { return .problem(NetworkProblem(sending: error)) }
        return step == .listening ? .listening : .sending
    }
}
