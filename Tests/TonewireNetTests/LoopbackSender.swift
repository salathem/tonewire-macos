// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// **The only way for a test to get anything that sends.** Another test looks into the source to make sure.
///
/// A `StreamSender` could send into a real network. So this ends the whole program, before any socket for
/// sending is open, unless the interface really is the loopback. And no packet reaches further than zero.
enum LoopbackSender {
    /// `seconds`: how long it listens before it sends.
    static func setup(
        _ pretence: SendPretence, announcementPort: UInt16, listenFor seconds: Double
    ) -> Transmission.Setup {
        let interface = Loopback.interface
        Loopback.mustBeLoopback(interface)
        precondition(!Loopback.forbiddenPorts.contains(announcementPort), "Others use this port")
        return Transmission.Setup(
            interface: interface, permit: pretence.permit.permit, listenFor: Int64(seconds * 1e9),
            announcementPort: announcementPort, look: pretence.look, isWiFi: pretence.isWiFi,
            hear: pretence.hear,
            open: { target, place, dscp, ticket throws(GroupSocket.Failure) in
                let new = try open(target, on: place.interface, dscp: dscp, with: ticket)
                pretence.note(new.descriptor, target.group, isEar: false)
                return new
            },
            pause: pretence.pause, secondsSince1900: pretence.secondsSince1900)
    }

    static func new(_ setup: Transmission.Setup) -> StreamSender { StreamSender(setup) }

    static func open(
        _ target: SendTarget, on interface: UInt32, dscp: UInt8 = 34,
        with ticket: SendPermit.Ticket = TestPermit.ticket
    ) throws(GroupSocket.Failure) -> SendSocket {
        let place = SendPlace(interface: interface, address: Loopback.address, hardwareAddress: nil)
        Loopback.mustBeLoopback(Loopback.interface)
        precondition(
            [0, if_nametoindex(Loopback.interface)].contains(interface)
                && !Loopback.forbiddenPorts.contains(target.port), "That would go into the network")
        let new = try SendSocket(
            to: target, at: place, dscp: dscp, with: ticket, from: Loopback.address, reach: 0)
        precondition(new.get(IP_MULTICAST_TTL, UInt8(1)) == 0, "That would reach too far")
        return new
    }

    /// Opens a socket exactly as the package does it, only to look at it. Nothing is sent, and then it is closed
    /// again.
    static func look(
        at target: SendTarget, from address: UInt32 = Loopback.address, dscp: UInt8 = 34
    ) throws(GroupSocket.Failure) -> (interface: Int32?, reach: UInt8?, typeOfService: Int32?) {
        Loopback.mustBeLoopback(Loopback.interface)
        let interface = if_nametoindex(Loopback.interface)
        let place = SendPlace(interface: interface, address: address, hardwareAddress: nil)
        let socket = try Transmission.openSocket(target, place, dscp, TestPermit.ticket)
        defer { socket.close() }
        return (
            socket.get(IP_MULTICAST_IF, ip_mreqn())?.imr_ifindex, socket.get(IP_MULTICAST_TTL, UInt8(0)),
            socket.get(IP_TOS, Int32(0)))
    }
}

/// Takes the place of a `NetworkWatch`: allows what a test wants, and says so again and again.
final class TestPermit: Sendable {
    private struct Content {
        var connection = 1
        var sound = true
        var clock = true
        var isSilent = false
    }

    let permit: SendPermit
    private let content = Mutex(Content())
    private let clock: Clock

    /// Real time, and what was slept.
    private final class Clock: Sendable {
        let slept = Atomic<Int64>(0)
        var now: Int64 { HostClock.now + slept.load(ordering: .relaxed) }
    }

    init(sound: Bool = true, clock: Bool = true) {
        let time = Clock()
        (self.clock, permit) = (time, SendPermit { time.now })
        change { ($0.sound, $0.clock) = (sound, clock) }
        run("Permit", isRealTime: false) { [weak self] in
            while let self {
                self.change { _ in }
                usleep(100_000)
            }
        }
    }

    private func change(_ change: (inout Content) -> Void) {
        content.withLock { content in
            change(&content)
            guard !content.isSilent else { return }
            permit.set(connection: content.connection, sound: content.sound, clock: content.clock)
        }
    }

    func allow(sound: Bool? = nil, clock: Bool? = nil) {
        change { ($0.sound, $0.clock) = (sound ?? $0.sound, clock ?? $0.clock) }
    }

    /// The cable is in another network now.
    func move(sound: Bool, clock: Bool) {
        change { ($0.connection, $0.sound, $0.clock) = ($0.connection + 1, sound, clock) }
    }

    /// The watch gets no time any more, or has it again.
    func fallSilent(_ yes: Bool) { change { $0.isSilent = yes } }

    /// The computer sleeps, and only the clock of the permit goes on. The watch is not awake yet.
    func sleep(_ seconds: Double) {
        fallSilent(true)
        clock.slept.add(Int64(seconds * 1e9), ordering: .relaxed)
    }

    /// For sockets that a test opens itself.
    static var ticket: SendPermit.Ticket {
        let permit = SendPermit { 0 }
        permit.set(connection: 1, sound: true, clock: true)
        return permit.ticket(for: .sound)!
    }
}

/// What a test pretends to a sender about the interface, the clock and the network. The interface itself is
/// always the loopback.
final class SendPretence: Sendable {
    /// Everything is allowed, until a test says something else.
    let permit = TestPermit()
    static let hardwareAddress = MACAddress([0, 0, 0x5E, 0, 0x53, 1])!

    private let place: Mutex<SendPlace?>
    private let wiFi = Atomic(false)
    private let seconds = Atomic<UInt64>(4_000_000_000)
    private let pauseLength = Atomic<Int64>(10 * FrameTime.second)
    /// How many announcements there were, whenever it had announced something.
    let counts = Mutex<[Int]>([])
    /// The last socket for a group, one that listens and one that sends.
    private let sockets = Mutex<(ears: [UInt32: Int32], outlets: [UInt32: Int32])>(([:], [:]))
    /// How many sockets were opened for sending.
    let outletCount = Atomic(0)
    private let holdsLook = Atomic(false)
    private let isHolding = Atomic(false)

    init(_ address: UInt32 = Loopback.address) { place = Mutex(Self.at(address)) }

    private static func at(_ address: UInt32?, _ hardware: MACAddress = hardwareAddress) -> SendPlace {
        SendPlace(
            interface: if_nametoindex(Loopback.interface), address: address, hardwareAddress: hardware)
    }

    @Sendable func look(_: String) -> SendPlace? {
        while holdsLook.load(ordering: .relaxed) {
            isHolding.store(true, ordering: .relaxed)
            usleep(1000)
        }
        isHolding.store(false, ordering: .relaxed)
        return place.withLock(\.self)
    }

    /// Whoever looks next waits until `letGo`. Like a network card that takes its time. `false`: nobody looked.
    func hold() async -> Bool {
        holdsLook.store(true, ordering: .relaxed)
        return await until { isHolding.load(ordering: .relaxed) }
    }

    func letGo() { holdsLook.store(false, ordering: .relaxed) }

    @Sendable func isWiFi(_: String) -> Bool { wiFi.load(ordering: .relaxed) }
    @Sendable func secondsSince1900() -> UInt64 { seconds.load(ordering: .relaxed) }
    @Sendable func pause(_ announcements: Int, _ bytes: Int) -> Int64 {
        counts.withLock { $0.append(announcements) }
        return pauseLength.load(ordering: .relaxed)
    }
    @Sendable func hear(_ group: UInt32, _ port: UInt16) throws(GroupSocket.Failure) -> GroupSocket {
        let new = try GroupSocket(group: group, port: port)
        note(new.descriptor, group, isEar: true)
        return new
    }

    func note(_ descriptor: Int32, _ group: UInt32, isEar: Bool) {
        if !isEar { outletCount.add(1, ordering: .relaxed) }
        sockets.withLock { if isEar { $0.ears[group] = descriptor } else { $0.outlets[group] = descriptor } }
    }

    /// The last socket for this group is still open. Other programs may listen there too, but not on this port.
    func isListening(to group: String, _ port: UInt16) -> Bool {
        guard let descriptor = sockets.withLock({ $0.ears[address(group)] }) else { return false }
        var place = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isOpen = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) == 0 }
        }
        return isOpen && place.sin_port == port.bigEndian
    }

    /// The last socket for this group works no more: its number now stands for something that is no socket.
    func breakSocket(of group: String, isEar: Bool) {
        let descriptor = sockets.withLock { (isEar ? $0.ears : $0.outlets)[address(group)] }
        let broken = BrokenSocket.new()
        precondition(descriptor.map { dup2(broken, $0) == $0 } == true)
        close(broken)
    }

    /// The interface is still there, but it has no address any more.
    func unplugCable() { place.withLock { $0 = Self.at(nil) } }
    func unplugAdapter() { place.withLock { $0 = nil } }
    func plugIn(_ address: UInt32 = Loopback.address, _ hardware: MACAddress = hardwareAddress) {
        place.withLock { $0 = Self.at(address, hardware) }
    }
    func becomeWiFi(_ yes: Bool) { wiFi.store(yes, ordering: .relaxed) }
    func setClock(_ new: UInt64) { seconds.store(new, ordering: .relaxed) }
    func announceEvery(_ seconds: Double) { pauseLength.store(Int64(seconds * 1e9), ordering: .relaxed) }
}

/// A sender on the loopback interface, and what a test wants to know about it.
struct Speaker {
    let pretence: SendPretence
    let sender: StreamSender
    let announcementPort: UInt16

    init(
        _ pretence: SendPretence = SendPretence(), announcementPort: UInt16 = Loopback.freePort(),
        listenFor seconds: Double = 0.4, change: (inout Transmission.Setup) -> Void = { _ in }
    ) {
        self.pretence = pretence
        self.announcementPort = announcementPort
        var setup = LoopbackSender.setup(pretence, announcementPort: announcementPort, listenFor: seconds)
        change(&setup)
        sender = LoopbackSender.new(setup)
    }

    func state(_ id: UInt64 = 7) -> SendingState? { sender.status[id]?.state }
}

/// Stands for the groups of another device in the same installation.
let reservedGroups = address("239.254.0.0")...address("239.254.0.255")

extension OwnStream {
    /// What most tests send.
    static func test(
        _ group: String, _ port: UInt16, id: UInt64 = 7, name: String = "In-ear café", format: SampleFormat = .l24,
        channels: Int = 2, lastVersion: UInt64 = 0
    ) -> OwnStream {
        OwnStream(
            id: id, name: name, group: group, port: port, reserved: reservedGroups, format: format,
            channels: channels, lastVersion: lastVersion)!
    }
}
