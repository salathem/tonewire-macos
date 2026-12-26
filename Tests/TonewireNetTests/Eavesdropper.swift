// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
@testable import TonewireNet

/// Another program that writes down everything that goes to one group, with all the details.
final class Eavesdropper: Sendable {
    struct Heard: Sendable {
        let arrival: Int64
        let bytes: [UInt8]
        /// How far it would still have reached, and how urgent it is.
        let reach: UInt8?
        let typeOfService: UInt8?

        var packet: RTPPacket? { bytes.withUnsafeBytes { RTPPacket($0) } }

        /// All samples, one frame after the other, as whole numbers. `bytesEach`: 3 for L24, 2 for L16.
        func samples(_ bytesEach: Int = 3) -> [Int32] {
            stride(from: 12, to: bytes.count, by: bytesEach).map { start in
                let raw = (0..<bytesEach).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[start + $1]) }
                let empty = UInt32(32 - 8 * bytesEach)
                return Int32(bitPattern: raw << empty) >> Int32(empty)
            }
        }
    }

    private let everything = Mutex<[Heard]>([])
    private let isClosing = Atomic(false)

    init(_ group: String, _ port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var yes: Int32 = 1
        var reserve: Int32 = 1 << 21
        var place = Loopback.socketAddress(IPv4.number(group)!, port)
        for option in [SO_REUSEADDR, SO_REUSEPORT] { setsockopt(descriptor, SOL_SOCKET, option, &yes, 4) }
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &reserve, 4)
        for option in [IP_RECVTTL, IP_RECVTOS] { setsockopt(descriptor, IPPROTO_IP, option, &yes, 4) }
        let works = withUnsafePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        precondition(works && Loopback.join(descriptor, group))
        run("Eavesdropper") { [self] in
            while !isClosing.load(ordering: .relaxed) {
                var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 50) > 0, let heard = Self.read(descriptor) else { continue }
                everything.withLock { $0.append(heard) }
            }
            close(descriptor)
        }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
    func forget() { everything.withLock { $0 = [] } }
    var count: Int { everything.withLock(\.count) }
    /// Copied while it is locked, see `Search`.
    var all: [Heard] { everything.withLock { $0.map(\.self) } }

    private static func read(_ descriptor: Int32) -> Heard? {
        var bytes = [UInt8](repeating: 0, count: 9000)
        var details = [UInt8](repeating: 0, count: 128)
        var length = 0
        var used = 0
        bytes.withUnsafeMutableBytes { bytes in
            details.withUnsafeMutableBytes { details in
                var part = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                withUnsafeMutablePointer(to: &part) { part in
                    var message = msghdr(
                        msg_name: nil, msg_namelen: 0, msg_iov: part, msg_iovlen: 1,
                        msg_control: details.baseAddress, msg_controllen: socklen_t(details.count), msg_flags: 0)
                    length = recvmsg(descriptor, &message, 0)
                    used = Int(message.msg_controllen)
                }
            }
        }
        guard length > 0 else { return nil }
        var found: [Int32: UInt8] = [:]
        details.withUnsafeBytes { details in
            var start = 0
            while start + 12 < used {
                let detail = details.loadUnaligned(fromByteOffset: start, as: cmsghdr.self)
                guard detail.cmsg_len > 12 else { return }
                if detail.cmsg_level == IPPROTO_IP { found[detail.cmsg_type] = details[start + 12] }
                start += (Int(detail.cmsg_len) + 3) & ~3
            }
        }
        return Heard(
            arrival: HostClock.now, bytes: Array(bytes[..<length]), reach: found[IP_RECVTTL],
            typeOfService: found[IP_RECVTOS])
    }
}
