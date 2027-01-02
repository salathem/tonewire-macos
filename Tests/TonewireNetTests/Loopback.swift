// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// Everything in these tests stays in this computer: only the loopback interface, with a reach of zero, and
/// never one of the ports that audio, announcements and network clocks use.
///
/// Every run takes other groups and ports. So several can run next to each other.
enum Loopback {
    static let forbiddenPorts: Set<UInt16> = [319, 320, 5004, 5005, 9875]
    static let address = UInt32(INADDR_LOOPBACK)
    private static let range = Int.random(in: 1...254)

    /// One of the groups of this run. Audio may never be sent there, so nobody can mistake it for a real one.
    static func group(_ number: Int) -> String { "239.255.\(range).\(number)" }

    /// One to which a `StreamSender` may send.
    static func audioGroup(_ number: Int) -> String { "239.254.\(range).\(number)" }

    /// One that nobody uses at the moment.
    static func freePort() -> UInt16 {
        while true {
            let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
            defer { close(descriptor) }
            var place = socketAddress(address, 0)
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

    static func socketAddress(_ address: UInt32, _ port: UInt16) -> sockaddr_in {
        var result = sockaddr_in()
        result.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        result.sin_family = sa_family_t(AF_INET)
        result.sin_addr.s_addr = address.bigEndian
        result.sin_port = port.bigEndian
        return result
    }

    /// Proves once, before any test joins a group, that everything stays in this computer. Otherwise it ends
    /// the whole program: this interface really is the loopback, and whoever joins there, joins nowhere else.
    /// With another system call it once went into the real network, without an error.
    static let interface: String = {
        let name = "lo0"
        mustBeLoopback(name)
        let place = NetworkPlace.now(name)
        let probe = group(250)
        let socket = try! GroupSocket(group: IPv4.number(probe)!, port: freePort())
        defer { socket.close() }
        try! socket.join(on: place!.interface)
        precondition(memberships(probe) == [name], "It joined somewhere else")
        return name
    }()

    /// Ends the whole program if this is any other interface, or none at all.
    static func mustBeLoopback(_ name: String) {
        var list: UnsafeMutablePointer<ifaddrs>?
        precondition(getifaddrs(&list) == 0)
        defer { freeifaddrs(list) }
        var next = list
        var isLoopback = false
        while let entry = next?.pointee {
            next = entry.ifa_next
            if String(cString: entry.ifa_name) == name { isLoopback = entry.ifa_flags & UInt32(IFF_LOOPBACK) != 0 }
        }
        precondition(
            isLoopback && NetworkPlace.now(name)?.address == address, "\(name) is not the loopback interface")
    }

    /// Joins a group on the loopback interface, with a socket of another program.
    static func join(_ descriptor: Int32, _ group: String) -> Bool {
        var request = group_req()
        request.gr_interface = if_nametoindex(interface)
        withUnsafeMutableBytes(of: &request.gr_group) {
            $0.storeBytes(of: socketAddress(IPv4.number(group)!, 0), as: sockaddr_in.self)
        }
        let size = socklen_t(MemoryLayout<group_req>.size)
        return request.gr_interface != 0 && setsockopt(descriptor, IPPROTO_IP, MCAST_JOIN_GROUP, &request, size) == 0
    }

    /// On which interfaces this computer belongs to a group at the moment.
    ///
    /// macOS sometimes keeps a group after everybody has left it, even after this program has ended. So a test that
    /// wants to see it empty needs one in which no other test has been.
    static func memberships(_ group: String) -> Set<String> {
        var list: UnsafeMutablePointer<ifmaddrs>?
        guard getifmaddrs(&list) == 0 else { return ["unknown"] }
        defer { freeifmaddrs(list) }
        var names: Set<String> = []
        var next = list
        while let entry = next?.pointee {
            next = entry.ifma_next
            guard let address = entry.ifma_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let place = entry.ifma_name, place.pointee.sa_family == sa_family_t(AF_LINK)
            else { continue }
            let number = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard number == IPv4.number(group) else { continue }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
            _ = place.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) {
                if_indextoname(UInt32($0.pointee.sdl_index), &name)
            }
            names.insert(String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        return names
    }
}

/// Sends packets to a group or to this computer. Refuses as soon as anything of it would go into the network.
final class LoopbackPost: Sendable {
    private let descriptor: Int32

    init() {
        descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var place = ip_mreqn(
            imr_multiaddr: in_addr(s_addr: 0), imr_address: in_addr(s_addr: 0),
            imr_ifindex: Int32(if_nametoindex(Loopback.interface)))
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &place, socklen_t(MemoryLayout<ip_mreqn>.size))
        var none: UInt8 = 0
        var yes: UInt8 = 1
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &none, 1)
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_LOOP, &yes, 1)
    }

    deinit { close(descriptor) }

    private var staysHere: Bool {
        var reach: UInt8 = 99
        var length = socklen_t(1)
        guard getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &reach, &length) == 0, reach == 0
        else { return false }
        var place = ip_mreqn()
        length = socklen_t(MemoryLayout<ip_mreqn>.size)
        guard getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &place, &length) == 0 else { return false }
        // Depending on the system this is the number of the interface or its address.
        let ours = Loopback.address.bigEndian
        return place.imr_ifindex == Int32(if_nametoindex(Loopback.interface))
            || place.imr_multiaddr.s_addr == ours || place.imr_address.s_addr == ours
    }

    /// Checks once per target, and then it sends.
    func target(_ address: UInt32, _ port: UInt16) -> Target {
        let isLocal = address == Loopback.address || (address >> 28 == 14 && staysHere)
        precondition(isLocal && !Loopback.forbiddenPorts.contains(port), "That would go into the network")
        return Target(post: self, address: Loopback.socketAddress(address, port))
    }

    func target(_ group: String, _ port: UInt16) -> Target { target(IPv4.number(group)!, port) }

    struct Target: @unchecked Sendable {
        fileprivate let post: LoopbackPost
        fileprivate let address: sockaddr_in

        func send(_ bytes: [UInt8]) {
            var address = address
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(post.descriptor, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}

/// Several streams, a packet every millisecond, on time like a good talker.
final class LoopbackTalkers: Sendable {
    private let port: UInt16
    /// By group.
    private let talkers: Mutex<[String: TestTalker]>
    private let isClosing = Atomic(false)
    /// When the packet went out whose first frame has this number.
    let sent = Mutex<[Int64: Int64]>([:])
    /// How many packets there were so far, per stream.
    let packet = Atomic(0)

    init(port: UInt16, _ talkers: [String: TestTalker]) {
        self.port = port
        self.talkers = Mutex(talkers)
        run("Talkers") { self.send() }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }

    func change(_ group: String, _ change: @Sendable (inout TestTalker) -> Void) {
        talkers.withLock { change(&$0[group]!) }
    }

    private func send() {
        let post = LoopbackPost()
        let beginning = HostClock.now
        var targets: [String: LoopbackPost.Target] = [:]
        var underway: [(due: Int64, frame: Int64, target: LoopbackPost.Target, bytes: [UInt8])] = []
        var packet = 0
        while !isClosing.load(ordering: .relaxed) {
            packet += 1
            self.packet.store(packet, ordering: .relaxed)
            let tick = beginning + Int64(packet) * FrameTime.millisecond
            let frame = Int64(packet) * 48
            // Always in the same order. Otherwise chance would decide whose packet is there first. And first
            // everything is calculated, then it waits. Otherwise the second packet would go out later by the
            // time the first one takes.
            for (group, talker) in talkers.withLock({ $0.sorted { $0.key < $1.key } }) where talker.isOn {
                guard let delay = talker.delay(packet, Double(tick - beginning) / 1e9) else { continue }
                let target = targets[group] ?? post.target(group, port)
                targets[group] = target
                let bytes = talker.bytes(frame, UInt16(truncatingIfNeeded: packet))
                let due = tick + Int64(delay * 1e6)
                let place = underway.lastIndex { $0.due <= due }.map { $0 + 1 } ?? 0
                underway.insert((due, frame, target, bytes), at: place)
            }
            // Nothing that is still to come is due before the next tick.
            while let first = underway.first, first.due < tick + FrameTime.millisecond {
                underway.removeFirst()
                mach_wait_until(HostClock.ticks(at: first.due))
                first.target.send(first.bytes)
                if first.frame % 4800 == 0 { sent.withLock { $0[first.frame] = HostClock.now } }
            }
            mach_wait_until(HostClock.ticks(at: tick))
        }
    }
}
