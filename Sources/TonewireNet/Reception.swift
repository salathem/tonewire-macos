// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Receiving, as long as it runs. Two threads share the work:
/// - `receive` has real-time priority, reads all sockets and hands on the sound.
/// - `maintain` opens and closes sockets and joins groups. With some network cards that can take
///   milliseconds, and it must never hold up the sound of the other streams.
final class Reception: Sendable {
    /// What the real-time thread has to know about a slot.
    private struct Slot: Sendable {
        var socket: GroupSocket?
        var expected: ExpectedStream?
        var timeline = 0
        /// Goes up whenever another stream comes into this slot.
        var number = 0
    }

    /// What does not work, as one number.
    private enum Trouble {
        static let none = 0
        static let noInterface = -1
        static let unusableTarget = -2
        // Above zero it is the number of the system.
    }

    /// What there is to tell about a slot. Every value stands for itself.
    private struct Display: ~Copyable {
        let trouble = Atomic(Trouble.none)
        let state = Atomic(0)
        let lost = Atomic(0)
        let late = Atomic(0)
        let hasOwnTime = Atomic(false)
        /// -1: there is none.
        let unannouncedPayloadType = Atomic(-1)
        let drifts = Atomic(0)
        /// 0: nobody knows.
        let bytesPerFrame = Atomic(0)
        let outages = Atomic(0)
        let lastOutage = Atomic<Int64>(0)
        let peak = Atomic<UInt32>(0)
        /// Where the last packet came from. 0: there was none.
        let source = Atomic<UInt32>(0)
        /// When a packet last came to this group.
        let lastPacket = Atomic<Int64>(0)
        /// 0: the socket is fine. Otherwise the number of the system.
        let broken = Atomic<Int32>(0)

        func clear() {
            trouble.store(Trouble.none, ordering: .relaxed)
            show(StreamStatus(), outages: (0, 0))
            peak.store(0, ordering: .relaxed)
            lastPacket.store(0, ordering: .relaxed)
            source.store(0, ordering: .relaxed)
            broken.store(0, ordering: .relaxed)
        }

        func show(_ status: StreamStatus, outages: (count: Int, last: Int64)) {
            state.store(Reception.word(for: status.state), ordering: .relaxed)
            lost.store(status.lost, ordering: .relaxed)
            late.store(status.late, ordering: .relaxed)
            hasOwnTime.store(status.hasOwnTime, ordering: .relaxed)
            unannouncedPayloadType.store(status.unannouncedPayloadType.map { Int($0) } ?? -1, ordering: .relaxed)
            drifts.store(status.drifts, ordering: .relaxed)
            bytesPerFrame.store(status.bytesPerFrame ?? 0, ordering: .relaxed)
            self.outages.store(outages.count, ordering: .relaxed)
            lastOutage.store(outages.last, ordering: .relaxed)
        }

        var status: StreamStatus {
            let bytesPerFrame = bytesPerFrame.load(ordering: .relaxed)
            return StreamStatus(
                state: Reception.state(for: state.load(ordering: .relaxed)), lost: lost.load(ordering: .relaxed),
                late: late.load(ordering: .relaxed), hasOwnTime: hasOwnTime.load(ordering: .relaxed),
                unannouncedPayloadType: UInt8(exactly: unannouncedPayloadType.load(ordering: .relaxed)),
                drifts: drifts.load(ordering: .relaxed), bytesPerFrame: bytesPerFrame > 0 ? bytesPerFrame : nil)
        }
    }

    typealias Look = @Sendable (_ interface: String) -> NetworkPlace?
    typealias Open = @Sendable (_ group: UInt32, _ port: UInt16) throws(GroupSocket.Failure) -> GroupSocket

    private static let lookAgainAfter = 2 * FrameTime.second
    private static let openAgainAfter = 2 * FrameTime.second
    /// If something still comes this long after joining, the next time is urgent again. A few packets right
    /// after it do not count.
    private static let ranAgainAfter = FrameTime.second
    /// No more packets of one stream are read before the sound goes on.
    private static let atOnce = 128
    private static let longestWait = 50 * FrameTime.millisecond

    private let interface: String
    private let look: Look
    private let open: Open
    private let sink: any BlockSink
    private let wanted: Mutex<[WantedStream]>
    /// Without a cable the interface has none, but it is still there.
    private let hasAddress = Atomic(true)
    /// If it cannot run at all: the number of the system.
    private let failure = Atomic<Int32>(0)
    private let slots = Mutex(Array(repeating: Slot(), count: Receiver.slots))
    /// Goes up whenever `slots` changes, and this is how far the real-time thread is.
    private let version = Atomic(0)
    private let versionTaken = Atomic(0)
    private let displays = InlineArray<8, Display> { _ in Display() }
    /// By timeline, see `Receiver.Timing`. Every value stands for itself.
    private struct Timing: ~Copyable {
        let patience = Atomic(Receiver.Timing().patience)
        let closeness = Atomic(Receiver.Timing().closeness)
    }
    private let timings = InlineArray<8, Timing> { _ in Timing() }
    /// -1: nothing is going out.
    private let longestDelay = Atomic<Int64>(-1)
    private let isClosing = Atomic(false)
    /// The real-time thread is gone, or never came.
    private let isFinished = Atomic(false)
    /// The real-time thread waits here for packets.
    private let queue: Int32
    private let waker = Waker()

    // For tests.
    /// How often it has joined a group and the network was told, all slots together.
    let joins = Atomic(0)
    /// How often the real-time thread has looked for packets.
    let turns = Atomic(0)

    init(
        interface: String, streams: [WantedStream], sink: any BlockSink,
        look: @escaping Look = NetworkPlace.now, open: @escaping Open = Reception.openSocket
    ) {
        self.interface = interface
        self.look = look
        self.open = open
        self.sink = sink
        wanted = Mutex(streams)
        queue = kqueue()
        if queue < 0 { failure.store(errno, ordering: .relaxed) }
        watch(EVFILT_USER, EV_ADD | EV_CLEAR)
    }

    deinit { if queue >= 0 { close(queue) } }

    @Sendable static func openSocket(_ group: UInt32, _ port: UInt16) throws(GroupSocket.Failure) -> GroupSocket {
        try GroupSocket(group: group, port: port)
    }

    /// Nobody may call the sink while somebody else still does. So it begins when `previous` has finished.
    func start(after previous: Reception?) {
        // Both threads hold on to this object until they are done.
        let error = startThread("Tonewire sockets") {
            previous?.waitUntilFinished()
            guard self.failure.load(ordering: .relaxed) == 0 else { return self.finish() }
            let error = startThread("Tonewire receive", isRealTime: true) { self.receive() }
            guard error == 0 else { return self.fail(error) }
            self.maintain()
        }
        if error != 0 { fail(error) }
    }

    func stop() {
        isClosing.store(true, ordering: .relaxed)
        nudge()
        waker.wake()
    }

    func want(_ streams: [WantedStream]) {
        wanted.withLock { $0 = streams }
        waker.wake()
    }

    private func fail(_ number: Int32) {
        failure.store(number, ordering: .relaxed)
        finish()
    }

    private func finish() { isFinished.store(true, ordering: .releasing) }

    private func waitUntilFinished() {
        while !isFinished.load(ordering: .acquiring) { usleep(500) }
    }

    /// Tells the system what the real-time thread waits for.
    private func watch(_ filter: Int32, _ action: Int32, _ options: Int32 = 0, descriptor: Int32 = 0) {
        var event = kevent(
            ident: UInt(descriptor), filter: Int16(filter), flags: UInt16(action), fflags: UInt32(options),
            data: 0, udata: nil)
        kevent(queue, &event, 1, nil, 0, nil)
    }

    private func ignore(_ socket: GroupSocket) { watch(EVFILT_READ, EV_DELETE, descriptor: socket.descriptor) }

    /// The real-time thread should have a look, even if no packet comes.
    private func nudge() { watch(EVFILT_USER, 0, NOTE_TRIGGER) }

    // MARK: - The real-time thread

    private func receive() {
        defer {
            finish()
            waker.wake()
        }
        let receiver = Receiver()
        var here = Array(repeating: Slot(), count: Receiver.slots)
        var taken = 0
        var delay = DelayMeter()
        let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
        let details = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.detailsLimit, alignment: 16)
        defer {
            packet.deallocate()
            details.deallocate()
        }
        while !isClosing.load(ordering: .relaxed) {
            turns.add(1, ordering: .relaxed)
            let new = version.load(ordering: .acquiring)
            // If the other thread is busy with it right now, it will be here again the next time.
            if new != taken, adopt(&here, receiver) {
                taken = new
                versionTaken.store(new, ordering: .releasing)
            }
            for i in timings.indices {
                let patience = timings[i].patience.load(ordering: .relaxed)
                let closeness = timings[i].closeness.load(ordering: .relaxed)
                receiver.set(Receiver.Timing(patience: patience, closeness: closeness), of: i)
            }
            wait(until: receiver.deadline(at: HostClock.now))
            var isEmpty = false
            var newest: Int64 = 0
            for _ in 0..<Self.atOnce where !isEmpty {
                isEmpty = true
                // In turns. Otherwise all of one stream would come after a pause before anything of the other.
                for slot in here.indices {
                    guard let arrival = readPacket(in: slot, &here, receiver, packet, details) else { continue }
                    isEmpty = false
                    newest = max(newest, arrival)
                }
            }
            // If there is still more, only as much time has passed for the receiver as it has seen.
            let now = isEmpty ? HostClock.now : newest
            while let block = receiver.nextBlock(at: now) {
                delay.take(HostClock.now - block.time, at: now)
                sink.take(SoundBlock(block, of: receiver))
            }
            show(receiver, delay, at: now)
        }
    }

    private func adopt(_ here: inout [Slot], _ receiver: Receiver) -> Bool {
        slots.withLockIfAvailable { new -> Bool in
            for slot in here.indices {
                if here[slot].number != new[slot].number {
                    // Nothing in between: even if it looks the same, it is another stream.
                    receiver.expect(nil, in: slot, on: new[slot].timeline)
                    // The other thread has cleared it too, but perhaps before the last packet of the old one.
                    displays[slot].source.store(0, ordering: .relaxed)
                    receiver.expect(new[slot].expected, in: slot, on: new[slot].timeline)
                }
                here[slot] = new[slot]
            }
            return true
        } ?? false
    }

    private func wait(until deadline: Int64?) {
        // Never longer than this, so that it also notices when nothing comes any more.
        let now = HostClock.now
        let time = min(max(deadline ?? .max, now) - now, Self.longestWait)
        var limit = timespec(tv_sec: 0, tv_nsec: Int(time))
        var event = kevent()
        kevent(queue, nil, 0, &event, 1, &limit)
    }

    /// One packet of this slot. The result is when it arrived. `nil`: there is none left.
    private func readPacket(
        in slot: Int, _ here: inout [Slot], _ receiver: Receiver, _ packet: UnsafeMutableRawBufferPointer,
        _ details: UnsafeMutableRawBufferPointer
    ) -> Int64? {
        guard let socket = here[slot].socket else { return nil }
        switch socket.read(packet, details: details) {
        case .nothing:
            return nil
        case .foreign:
            return HostClock.now
        case .packet(let length, let source, let arrival):
            displays[slot].lastPacket.store(arrival, ordering: .relaxed)
            displays[slot].source.store(source, ordering: .relaxed)
            let bytes = UnsafeRawBufferPointer(rebasing: packet[..<length])
            receiver.take(bytes, from: source, in: slot, arrival: arrival)
            return arrival
        case .broken(let number):
            // Never run in circles with real-time priority. The other thread opens a new one. In this order,
            // because it may be about to watch it only now.
            displays[slot].broken.store(number, ordering: .sequentiallyConsistent)
            ignore(socket)
            here[slot].socket = nil
            waker.wake()
            return nil
        }
    }

    private func show(_ receiver: Receiver, _ delay: DelayMeter, at now: Int64) {
        for slot in 0..<Receiver.slots {
            displays[slot].show(receiver.status(of: slot, at: now), outages: receiver.outages(in: slot))
            // As a bit pattern: for numbers above zero the order is the same.
            displays[slot].peak.max(receiver.takePeak(in: slot).bitPattern, ordering: .relaxed)
        }
        longestDelay.store(delay.value(at: now) ?? -1, ordering: .relaxed)
    }

    // MARK: - The other thread

    /// A socket and what happened to it.
    private struct Line {
        var wanted: WantedStream?
        var socket: GroupSocket?
        /// The number of the interface on which we joined the group. 0: nowhere.
        var interface: UInt32 = 0
        var joined: Int64 = 0
        /// How often it has joined again since the last sound. If nothing has ever come, there is no hurry.
        var attempts = 2
        var nextOpening: Int64 = 0
    }

    /// What the real-time thread has to know.
    private struct Changes {
        var isAny = false
        var new: [(slot: Int, socket: GroupSocket)] = []
        /// To be closed, but not before it has stopped reading them.
        var old: [GroupSocket] = []
    }

    private func maintain() {
        var lines = Array(repeating: Line(), count: Receiver.slots)
        var interface: UInt32 = 0
        var looked: Int64?
        while !isClosing.load(ordering: .relaxed) {
            let now = HostClock.now
            if looked.map({ now - $0 >= Self.lookAgainAfter }) ?? true {
                let place = look(self.interface)
                interface = place?.interface ?? 0
                looked = now
                let hasAddress = place?.address != nil
                // The cable is back: nobody out there knows yet that we are listening (SPEC section 5).
                if hasAddress, !self.hasAddress.load(ordering: .relaxed) {
                    for slot in lines.indices { lines[slot].attempts = 0 }
                }
                self.hasAddress.store(hasAddress, ordering: .relaxed)
            }
            var changes = Changes()
            let wanted = wanted.withLock(\.self)
            for slot in lines.indices {
                let stream = wanted.first { $0.slot == slot }
                update(&lines[slot], slot, to: stream, on: interface, at: now, &changes)
            }
            if changes.isAny {
                version.add(1, ordering: .releasing)
                nudge()
                waitForAnswer()
                for (slot, socket) in changes.new {
                    watch(EVFILT_READ, EV_ADD, descriptor: socket.descriptor)
                    // If it has broken in the meantime, the real-time thread was too early to end this, and
                    // would never get any rest. If it breaks only now, it is not too early any more.
                    if displays[slot].broken.load(ordering: .sequentiallyConsistent) != 0 { ignore(socket) }
                }
            }
            // Only now it is certain that nobody reads them any more.
            for socket in changes.old { socket.close() }
            // No longer than until somebody should join again.
            let next = lines.indices.map { lines[$0].interface == 0 ? .max : joinsAgain(lines[$0], $0) }.min()!
            let pause = max(0, next - HostClock.now) / FrameTime.millisecond
            waker.wait(atMost: Int(min(pause, 249)) + 1)
        }
        while !isFinished.load(ordering: .acquiring) { waker.wait(atMost: 100) }
        for line in lines { line.socket?.close() }
    }

    private func waitForAnswer() {
        let latest = version.load(ordering: .relaxed)
        while versionTaken.load(ordering: .acquiring) != latest, !isFinished.load(ordering: .acquiring) {
            usleep(500)
        }
    }

    /// Then it joins the group again, if nothing comes until then.
    ///
    /// If the network has no querier, the switch forgets every few minutes that somebody listens here, and
    /// every second until we join again is silent. Not less than 0.4 s: we have measured jams of up to
    /// 300 ms, and whoever leaves and comes back in one may lose even more. If it stays silent, it tries less
    /// and less often, down to every five seconds: a talker that is switched off should not cause a flood.
    private func joinsAgain(_ line: Line, _ slot: Int) -> Int64 {
        let patience = switch line.attempts {
        case 0: 400 * FrameTime.millisecond
        case 1: FrameTime.second
        case 2: 3 * FrameTime.second
        default: 5 * FrameTime.second
        }
        return max(line.joined, displays[slot].lastPacket.load(ordering: .relaxed)) + patience
    }

    /// Brings a slot to where it should be.
    private func update(
        _ line: inout Line, _ slot: Int, to wanted: WantedStream?, on interface: UInt32, at now: Int64,
        _ changes: inout Changes
    ) {
        if wanted != line.wanted {
            if let socket = line.socket { changes.old.append(socket) }
            line = Line(wanted: wanted)
            changes.isAny = true
            slots.withLock { 
                $0[slot] = Slot(
                    expected: wanted?.expected, timeline: wanted?.timeline ?? $0[slot].timeline,
                    number: $0[slot].number + 1)
            }
            displays[slot].clear()
        }
        guard let wanted else { return }
        guard let group = IPv4.number(wanted.group), IPv4.isMulticast(wanted.group), wanted.port > 0 else {
            return displays[slot].trouble.store(Trouble.unusableTarget, ordering: .relaxed)
        }
        let broken = displays[slot].broken.exchange(0, ordering: .relaxed)
        if broken != 0, let socket = line.socket {
            changes.old.append(socket)
            (line.socket, line.interface, line.nextOpening) = (nil, 0, now + Self.openAgainAfter)
            slots.withLock { $0[slot].socket = nil }
            displays[slot].trouble.store(Int(broken), ordering: .relaxed)
            changes.isAny = true
        }
        if line.socket == nil {
            guard now >= line.nextOpening else { return }
            do throws(GroupSocket.Failure) {
                let new = try open(group, wanted.port)
                line.socket = new
                slots.withLock { $0[slot].socket = new }
                changes.new.append((slot, new))
                changes.isAny = true
            } catch {
                displays[slot].trouble.store(Int(error.number), ordering: .relaxed)
                line.nextOpening = now + Self.openAgainAfter
                return
            }
        }
        join(&line, slot, on: interface, at: now)
    }

    private func join(_ line: inout Line, _ slot: Int, on interface: UInt32, at now: Int64) {
        guard let socket = line.socket else { return }
        guard interface != 0 else {
            if line.interface != 0 { socket.leave(line.interface) }
            (line.interface, line.attempts) = (0, 0)
            return displays[slot].trouble.store(Trouble.noInterface, ordering: .relaxed)
        }
        let lastPacket = displays[slot].lastPacket.load(ordering: .relaxed)
        if lastPacket - line.joined >= Self.ranAgainAfter { line.attempts = 0 }
        guard line.interface != interface || now >= joinsAgain(line, slot) else { return }
        if line.interface == interface { line.attempts += 1 }
        if line.interface != 0 { socket.leave(line.interface) }
        line.joined = now
        do throws(GroupSocket.Failure) {
            if try socket.join(on: interface) { joins.add(1, ordering: .relaxed) }
            line.interface = interface
            displays[slot].trouble.store(Trouble.none, ordering: .relaxed)
        } catch {
            line.interface = 0
            displays[slot].trouble.store(Int(error.number), ordering: .relaxed)
        }
    }

    /// By timeline.
    func set(_ new: [Receiver.Timing]) {
        for (i, timing) in new.enumerated() where i < timings.count {
            timings[i].patience.store(timing.patience, ordering: .relaxed)
            timings[i].closeness.store(timing.closeness, ordering: .relaxed)
        }
    }

    // MARK: - Reading it off

    /// By slot.
    var status: [Int: ReceptionStatus] {
        let known = Set(wanted.withLock(\.self).map(\.slot)).intersection(0..<Receiver.slots)
        return Dictionary(uniqueKeysWithValues: known.map { ($0, status(of: $0)) })
    }

    var delay: Int64? {
        let longest = longestDelay.load(ordering: .relaxed)
        return longest < 0 ? nil : longest
    }

    private func status(of slot: Int) -> ReceptionStatus {
        let (stream, source) = (displays[slot].status, displays[slot].source.load(ordering: .relaxed))
        return ReceptionStatus(
            problem: problem(in: slot, stream.state), stream: stream,
            peak: Float(bitPattern: displays[slot].peak.exchange(0, ordering: .relaxed)),
            outages: displays[slot].outages.load(ordering: .relaxed),
            lastOutage: displays[slot].lastOutage.load(ordering: .relaxed),
            source: source == 0 ? nil : source)
    }

    private func problem(in slot: Int, _ state: StreamState) -> NetworkProblem? {
        let failure = failure.load(ordering: .relaxed)
        guard failure == 0 else { return NetworkProblem(number: failure) }
        switch displays[slot].trouble.load(ordering: .relaxed) {
        case Trouble.noInterface: return .noInterface
        case Trouble.unusableTarget: return .unusableTarget
        case Trouble.none:
            // If nothing comes and we have no address, it is the cable and not the talker. If something
            // comes all the same, everything is fine.
            let isMissing = state == .searching || state == .gone
            return isMissing && !hasAddress.load(ordering: .relaxed) ? .noAddress : nil
        case let number: return NetworkProblem(number: Int32(number))
        }
    }

    /// A state as one number: which one it is at the bottom, and its value above.
    private static func word(for state: StreamState) -> Int {
        switch state {
        case .searching: 0
        case .playing: 1
        case .silent: 2
        case .gone: 3
        case .unreadable: 4
        case .otherChannels(let number): 5 | number << 8
        case .otherRate(let number): 6 | number << 8
        case .otherPayloadType(let number): 7 | Int(number) << 8
        }
    }

    private static func state(for word: Int) -> StreamState {
        switch word & 0xFF {
        case 1: .playing
        case 2: .silent
        case 3: .gone
        case 4: .unreadable
        case 5: .otherChannels(word >> 8)
        case 6: .otherRate(word >> 8)
        case 7: .otherPayloadType(UInt8(word >> 8))
        default: .searching
        }
    }
}
