// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// A socket that only hears what goes to one group (multicast). It never sends anything.
///
/// **It shares the port and takes nothing away from anybody** (SPEC section 3). Other drivers on the same
/// computer use the same port. So it is bound to the address of the group and not to all addresses: it never
/// gets what is meant for this computer alone, and the system never has to choose who such a packet belongs
/// to. What goes to the group is delivered to everybody who listens. With both options (`SO_REUSEADDR` and
/// `SO_REUSEPORT`) others may still come after us. Only a program that opens the port without any option,
/// and later than we do, does not get it.
struct GroupSocket: Sendable {
    enum Reading {
        case nothing
        /// Not for us.
        case foreign
        /// `source` is the address it came from, and `arrival` the time at which the system received it.
        case packet(length: Int, source: UInt32, arrival: Int64)
        /// It will never give anything again. With the number of the system.
        case broken(Int32)
    }

    struct Failure: Error { let number: Int32 }

    /// Enough for 4 ms with 8 channels, even if the network brings such a packet in several parts.
    static let packetLimit = 9000
    static let detailsLimit = 128
    /// Half a second of one stream, in case the computer is stuck for a moment.
    private static let reserve: Int32 = 1 << 20

    let descriptor: Int32
    /// As in a packet, that is in the byte order of the network.
    private let group: in_addr

    /// `group` as a number: 239.0.0.1 is 0xEF000001. Only a `NetworkClock` and tests give another
    /// `localAddress`.
    init(group: UInt32, port: UInt16, localAddress: UInt32? = nil) throws(Failure) {
        self.init(wrapping: socket(AF_INET, SOCK_DGRAM, 0), group: group)
        guard descriptor >= 0 else { throw Failure(number: errno) }
        var local = Self.address(in_addr(s_addr: (localAddress ?? group).bigEndian), port)
        // The reserve may turn out smaller. Everything else must work.
        _ = set(SOL_SOCKET, SO_RCVBUF, Self.reserve)
        let works = fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0
            && set(SOL_SOCKET, SO_REUSEADDR, 1) && set(SOL_SOCKET, SO_REUSEPORT, 1)
            && set(IPPROTO_IP, IP_RECVPKTINFO, 1) && set(SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, 1)
            && withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        guard works else {
            let number = errno
            close()
            throw Failure(number: number)
        }
    }

    /// Without opening anything. Only tests use it, with something that is not such a socket.
    init(wrapping descriptor: Int32, group: UInt32) {
        self.descriptor = descriptor
        self.group = in_addr(s_addr: group.bigEndian)
    }

    func close() { _ = Darwin.close(descriptor) }

    /// From now on the network delivers this group to the interface with this number. `false`: it already did,
    /// so nobody out there was told anything. To tell them again, leave first.
    ///
    /// Not with `IP_ADD_MEMBERSHIP`. On macOS it also takes an `ip_mreqn`, but it ignores the number in it
    /// without an error, and joins on the interface that leads to the internet.
    @discardableResult func join(on interface: UInt32) throws(Failure) -> Bool {
        if change(MCAST_JOIN_GROUP, interface) { return true }
        guard errno == EADDRINUSE else { throw Failure(number: errno) }
        return false
    }

    /// If that fails, we were no longer a member there, for example because the interface is gone.
    func leave(_ interface: UInt32) { _ = change(MCAST_LEAVE_GROUP, interface) }

    private func change(_ option: Int32, _ interface: UInt32) -> Bool {
        // 0 would mean any interface, but the user chose one (SPEC section 5).
        guard interface != 0 else {
            errno = ENXIO
            return false
        }
        var request = group_req()
        request.gr_interface = interface
        withUnsafeMutableBytes(of: &request.gr_group) {
            $0.storeBytes(of: Self.address(group, 0), as: sockaddr_in.self)
        }
        return setsockopt(descriptor, IPPROTO_IP, option, &request, socklen_t(MemoryLayout<group_req>.size)) == 0
    }

    static func address(_ address: in_addr, _ port: UInt16) -> sockaddr_in {
        sockaddr_in(
            sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
            sin_port: port.bigEndian, sin_addr: address, sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    }

    private func set(_ level: Int32, _ option: Int32, _ value: Int32) -> Bool {
        var value = value
        return setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    // MARK: Reading

    /// The next packet, without waiting and without allocating memory. `details` has room for
    /// `detailsLimit` bytes.
    func read(_ packet: UnsafeMutableRawBufferPointer, details: UnsafeMutableRawBufferPointer) -> Reading {
        var talker = sockaddr_in()
        var part = iovec(iov_base: packet.baseAddress, iov_len: packet.count)
        return withUnsafeMutablePointer(to: &talker) { talker in
            withUnsafeMutablePointer(to: &part) { part in
                var message = msghdr(
                    msg_name: talker, msg_namelen: socklen_t(MemoryLayout<sockaddr_in>.size), msg_iov: part,
                    msg_iovlen: 1, msg_control: details.baseAddress, msg_controllen: socklen_t(details.count),
                    msg_flags: 0)
                var length: Int
                repeat { length = recvmsg(descriptor, &message, 0) } while length < 0 && errno == EINTR
                guard length >= 0 else { return errno == EAGAIN ? .nothing : .broken(errno) }
                // The port also belongs to others. What did not go to our group is none of our business
                // (SPEC section 2).
                let known = UnsafeRawBufferPointer(details).prefix(Int(message.msg_controllen))
                guard let (destination, arrival) = Self.read(UnsafeRawBufferPointer(rebasing: known)),
                      destination == group.s_addr
                else { return .foreign }
                return .packet(
                    length: length, source: UInt32(bigEndian: talker.pointee.sin_addr.s_addr),
                    arrival: HostClock.time(ofTicks: arrival))
            }
        }
    }

    /// The system adds several details to every packet, each with a header of its own. Here: where it went,
    /// and when it came.
    private static func read(_ details: UnsafeRawBufferPointer) -> (destination: in_addr_t, arrival: UInt64)? {
        let header = MemoryLayout<cmsghdr>.size
        var destination: in_addr_t?
        var arrival: UInt64?
        var start = 0
        while start + header <= details.count {
            let detail = details.loadUnaligned(fromByteOffset: start, as: cmsghdr.self)
            let length = Int(detail.cmsg_len)
            guard length >= header, start + length <= details.count else { break }
            func holds<T>(_ level: Int32, _ type: Int32, _: T.Type) -> Bool {
                detail.cmsg_level == level && detail.cmsg_type == type && length >= header + MemoryLayout<T>.size
            }
            if holds(IPPROTO_IP, IP_PKTINFO, in_pktinfo.self) {
                let info = details.loadUnaligned(fromByteOffset: start + header, as: in_pktinfo.self)
                destination = info.ipi_addr.s_addr
            } else if holds(SOL_SOCKET, SCM_TIMESTAMP_MONOTONIC, UInt64.self) {
                arrival = details.loadUnaligned(fromByteOffset: start + header, as: UInt64.self)
            }
            // The next header begins at a multiple of 4 bytes.
            start += (length + 3) & ~3
        }
        guard let destination, let arrival else { return nil }
        return (destination, arrival)
    }
}
