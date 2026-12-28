// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireEngine
@testable import TonewireNet

/// A real `StreamSender` and a real `NetworkClock`, but only on the loopback interface.
///
/// **The only way for a test of the engine to get anything that sends.** It ends the whole program, before
/// any socket for sending is open, unless the interface really is the loopback. No packet reaches further
/// than zero, and none goes to a port that audio, announcements or network clocks use.
final class LoopbackNetwork: Sendable {
    static let name = "lo0"
    static let address = UInt32(INADDR_LOOPBACK)
    private static let range = Int.random(in: 1...254)
    private static let forbiddenPorts: Set<UInt16> = [319, 320, 5004, 5005, 9875]
    /// To these groups a `StreamSender` may send. Every run takes others.
    static func group(_ number: Int) -> String { "239.253.\(range).\(number)" }
    private static let clockGroup = TonewireTestSupport.address("239.255.\(range).130")

    let port = freePort()
    let announcementPort = freePort()
    private let clockPorts = [freePort(), freePort()]
    /// Where the interface says it is. `nil`: it is gone.
    private let place = Mutex<UInt32??>(.some(address))
    private let isWiFi = Atomic(false)
    /// Ahead of the clock of this computer.
    private let ahead: Int64 = 1_798_761_600 * FrameTime.second
    private let hasClock = Atomic(false)
    private let isClosing = Atomic(false)

    init() {
        Self.mustBeLoopback()
        precondition(startThread("Clock of a test") { [self] in giveTime() } == 0)
    }

    /// Only this ends its thread.
    func close() { isClosing.store(true, ordering: .relaxed) }

    // MARK: - What can happen

    func startClock() { hasClock.store(true, ordering: .relaxed) }
    func stopClock() { hasClock.store(false, ordering: .relaxed) }
    func unplugCable() { place.withLock { $0 = .some(nil) } }
    func unplugAdapter() { place.withLock { $0 = nil } }
    func plugIn(_ address: UInt32 = address) { place.withLock { $0 = address } }

    // MARK: - For the engine

    /// The name of the interface does not matter: it always is the loopback.
    @Sendable func open(_: String) -> any StreamOutlet {
        Self.mustBeLoopback()
        let place: @Sendable () -> UInt32?? = { [self] in place.withLock(\.self) }
        let interface = if_nametoindex(Self.name)
        let clock = NetworkClock(NetworkClock.Source(
            interface: Self.name, group: Self.clockGroup, ports: clockPorts,
            look: { _ in place().map { NetworkPlace(interface: interface, address: $0) } }))
        clock.start()
        let setup = Transmission.Setup(
            interface: Self.name, clock: clock, listenFor: FrameTime.second / 2,
            announcementPort: announcementPort,
            look: { _ in place().map { SendPlace(interface: interface, address: $0, hardwareAddress: nil) } },
            isWiFi: { _ in false },
            open: { target, place, dscp throws(GroupSocket.Failure) in
                try Self.socket(to: target, place.interface, dscp)
            })
        return Outlet(clock: clock, sender: StreamSender(setup))
    }

    private struct Outlet: StreamOutlet {
        let clock: NetworkClock
        let sender: StreamSender
        func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
            sender.begin(stream, from: source)
        }
        func stop() {
            sender.stop()
            clock.stop()
        }
        func wakeUp() { clock.start() }
        var status: [UInt64: SendingStatus] { sender.status }
    }

    private static func socket(
        to target: SendTarget, _ interface: UInt32, _ dscp: UInt8
    ) throws(GroupSocket.Failure) -> SendSocket {
        mustBeLoopback()
        precondition(
            interface == if_nametoindex(name) && !forbiddenPorts.contains(target.port),
            "That would go into the network")
        let place = SendPlace(interface: interface, address: address, hardwareAddress: nil)
        let new = try SendSocket(to: target, at: place, dscp: dscp, from: address, reach: 0)
        precondition(new.get(IP_MULTICAST_TTL, UInt8(1)) == 0, "That would reach too far")
        return new
    }

    // MARK: - The clock

    /// Eight times per second, like a real one.
    private func giveTime() {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(descriptor) }
        var here = ip_mreqn(
            imr_multiaddr: in_addr(s_addr: 0), imr_address: in_addr(s_addr: 0),
            imr_ifindex: Int32(if_nametoindex(Self.name)))
        var none: UInt8 = 0
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &here, socklen_t(MemoryLayout<ip_mreqn>.size))
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &none, 1)
        var reach: UInt8 = 99
        var length = socklen_t(1)
        getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &reach, &length)
        precondition(reach == 0 && clockPorts.allSatisfy { !Self.forbiddenPorts.contains($0) })
        var clock = TestClock()
        clock.announcePower = -1
        func send(_ bytes: [UInt8], _ port: UInt16) {
            var target = GroupSocket.address(in_addr(s_addr: Self.clockGroup.bigEndian), port)
            _ = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var sequence: UInt16 = 0
        while !isClosing.load(ordering: .relaxed) {
            if hasClock.load(ordering: .relaxed) {
                sequence &+= 1
                if sequence % 4 == 0 { send(clock.announce(sequence), clockPorts[1]) }
                send(clock.sync(sequence, sent: HostClock.now + ahead), clockPorts[0])
            }
            usleep(125_000)
        }
    }

    // MARK: - Certainty

    /// Ends the whole program if this is any other interface, or none at all.
    static func mustBeLoopback() {
        var list: UnsafeMutablePointer<ifaddrs>?
        precondition(getifaddrs(&list) == 0)
        defer { freeifaddrs(list) }
        var next = list
        var isLoopback = false
        while let entry = next?.pointee {
            next = entry.ifa_next
            if String(cString: entry.ifa_name) == name {
                isLoopback = entry.ifa_flags & UInt32(IFF_LOOPBACK) != 0
            }
        }
        precondition(
            isLoopback && NetworkPlace.now(name)?.address == address, "This is not the loopback interface")
    }

    /// One that nobody uses at the moment.
    private static func freePort() -> UInt16 {
        while true {
            let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            defer { Darwin.close(descriptor) }
            var place = GroupSocket.address(in_addr(s_addr: address.bigEndian), 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let works = withUnsafeMutablePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            let port = UInt16(bigEndian: place.sin_port)
            if works, port > 10_000, !forbiddenPorts.contains(port) { return port }
        }
    }
}

/// Another program that writes down everything that goes to one group.
final class Listener: Sendable {
    private let everything = Mutex<[[UInt8]]>([])
    private let isClosing = Atomic(false)

    init(_ group: UInt32, _ port: UInt16) {
        LoopbackNetwork.mustBeLoopback()
        let socket = try! GroupSocket(group: group, port: port)
        try! socket.join(on: if_nametoindex(LoopbackNetwork.name))
        let error = startThread("Listener of a test") { [self] in
            let packet = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.packetLimit, alignment: 16)
            let details = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.detailsLimit, alignment: 16)
            while !isClosing.load(ordering: .relaxed) {
                var event = pollfd(fd: socket.descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 50) > 0 else { continue }
                if case .packet(let length, _, _) = socket.read(packet, details: details) {
                    let bytes = [UInt8](packet[..<length])
                    everything.withLock { $0.append(bytes) }
                }
            }
            socket.close()
            packet.deallocate()
            details.deallocate()
        }
        precondition(error == 0)
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
    func forget() { everything.withLock { $0 = [] } }
    var count: Int { everything.withLock(\.count) }
    var all: [[UInt8]] { everything.withLock { $0.map(\.self) } }
    var timestamps: [UInt32] {
        all.compactMap { bytes in bytes.withUnsafeBytes { RTPPacket($0)?.timestamp } }
    }

    /// Of one channel, from -1 to 1. Only for L24.
    func samples(of channel: Int, _ channels: Int) -> [Double] {
        all.flatMap { bytes in
            stride(from: 12 + 3 * channel, to: bytes.count, by: 3 * channels).map { place in
                let number =
                    Int32(bytes[place]) << 24 | Int32(bytes[place + 1]) << 16 | Int32(bytes[place + 2]) << 8
                return Double(number >> 8) / 8_388_608
            }
        }
    }
}

/// A thread that behaves like the one of a card, with a clock 40 millionths too fast. Every channel has a
/// value of its own.
final class CardThread: Sendable {
    private let isClosing = Atomic(false)

    static func value(_ channel: Int) -> Double { Double(channel + 1) / 80 }

    init(_ card: PretendedCard, channels: Int) {
        let error = startThread("Card of a test", isRealTime: true) { [self] in
            let frames = 256
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: frames * channels)
            defer { samples.deallocate() }
            for i in 0..<frames * channels { samples[i] = Float(Self.value(i % channels)) }
            let beginning = HostClock.now
            let length = Double(frames) * 1e9 / (48_000 * (1 + 40e-6))
            var block = 0.0
            while !isClosing.load(ordering: .relaxed) {
                let time = beginning + Int64(block * length)
                block += 1
                mach_wait_until(HostClock.ticks(at: beginning + Int64(block * length)))
                card.give { toNetwork in
                    toNetwork.take(frames: frames, at: time) { channel in
                        channel < channels ? (UnsafePointer(samples + channel), channels) : nil
                    }
                }
            }
        }
        precondition(error == 0)
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
}
