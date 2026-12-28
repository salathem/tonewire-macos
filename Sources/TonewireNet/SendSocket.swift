// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import TonewireCore

/// A socket for one single target. **This is the only file in the package from which anything goes out into the
/// network**, and only a `Transmission` uses it.
///
/// How far its packets reach comes from the same `SendTarget` as the description (SPEC section 3). So audio can
/// never go out over the socket for announcements, which reaches further.
struct SendSocket: Sendable {
    let descriptor: Int32
    private let target: SendTarget
    /// Only as long as this is valid anything goes out.
    private let ticket: SendPermit.Ticket

    /// If it is not certain that everything goes out on this interface, there is no socket.
    ///
    /// It is bound to our own address there. If that goes away because somebody moves the cable, the system
    /// itself should let nothing out any more. Its own port is any free one.
    ///
    /// Only tests give `local` and `reach`: then it is bound to another address, and reaches less far.
    init(
        to target: SendTarget, at place: SendPlace, dscp: UInt8, with ticket: SendPermit.Ticket,
        from local: UInt32? = nil, reach: UInt8? = nil
    ) throws(GroupSocket.Failure) {
        guard place.interface != 0, let address = local ?? place.address
        else { throw GroupSocket.Failure(number: ENXIO) }
        self.init(wrapping: socket(AF_INET, SOCK_DGRAM, 0), to: target, with: ticket)
        guard descriptor >= 0 else { throw GroupSocket.Failure(number: errno) }
        let interface = Int32(bitPattern: place.interface)
        let reach = reach ?? target.timeToLive
        var own = GroupSocket.address(in_addr(s_addr: address.bigEndian), 0)
        let outside = ip_mreqn(
            imr_multiaddr: in_addr(s_addr: 0), imr_address: in_addr(s_addr: 0), imr_ifindex: interface)
        let works = withUnsafePointer(to: &own) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        } && fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            && set(IP_MULTICAST_IF, outside) && set(IP_MULTICAST_TTL, reach)
        guard works else {
            let number = errno
            close()
            throw GroupSocket.Failure(number: number)
        }
        // If that does not work, only the priority is missing. There are no more than 64 classes.
        _ = set(IP_TOS, Int32(dscp < 64 ? dscp : 0) << 2)
        // When joining a group, macOS once took no notice of the number of the interface, without an error. So
        // here we look at what is really valid.
        guard get(IP_MULTICAST_IF, ip_mreqn())?.imr_ifindex == interface, get(IP_MULTICAST_TTL, UInt8(0)) == reach
        else {
            close()
            throw GroupSocket.Failure(number: ENXIO)
        }
    }

    /// Without opening anything. Only tests use it, with something that is not such a socket.
    init(wrapping descriptor: Int32, to target: SendTarget, with ticket: SendPermit.Ticket) {
        self.descriptor = descriptor
        self.target = target
        self.ticket = ticket
    }

    func close() { _ = Darwin.close(descriptor) }

    /// Never waits and allocates no memory. 0: it is on its way. Otherwise the number of the system.
    func transmit(_ packet: UnsafeRawBufferPointer) -> Int32 {
        // Asked again for every single packet, also for announcements (SPEC section 3).
        guard target.isAllowed else { return EPERM }
        // The cable may have come into another network a moment ago, or the computer was asleep.
        guard ticket.isValid else { return ENETDOWN }
        var destination = GroupSocket.address(in_addr(s_addr: target.group.bigEndian), target.port)
        return withUnsafePointer(to: &destination) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                let size = socklen_t(MemoryLayout<sockaddr_in>.size)
                return sendto(descriptor, packet.baseAddress, packet.count, 0, $0, size) == packet.count ? 0 : errno
            }
        }
    }

    private func set<T>(_ option: Int32, _ value: T) -> Bool {
        withUnsafeBytes(of: value) {
            setsockopt(descriptor, IPPROTO_IP, option, $0.baseAddress, socklen_t($0.count)) == 0
        }
    }

    /// What is valid for an option at the moment. `empty` only says how large the answer is.
    func get<T>(_ option: Int32, _ empty: T) -> T? {
        var value = empty
        var size = socklen_t(MemoryLayout<T>.size)
        let works = withUnsafeMutableBytes(of: &value) {
            getsockopt(descriptor, IPPROTO_IP, option, $0.baseAddress, &size) == 0
        }
        return works ? value : nil
    }
}
