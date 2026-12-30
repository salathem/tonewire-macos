// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// Who the system has heard of on its networks (the ARP table). **It only reads what is already there.** It
/// asks nobody, and the network notices nothing.
///
/// macOS asks the router for its hardware address when an address comes, and if nobody answers, again once a
/// minute. In one case it stops asking. But whenever anything on this computer talks to the router, the
/// answer is in here.
enum NeighbourTable {
    struct Neighbour: Equatable, Sendable {
        /// Written like macOS does it elsewhere: `00:00:5e:00:53:01`.
        var hardware: String
        /// How long ago it has last answered, in nanoseconds.
        var age: Int64
    }

    /// The one with this address on this interface. `nil`: it has not answered, or nobody has asked.
    static func neighbour(_ address: UInt32, on interface: UInt32) -> Neighbour? {
        guard let table = read(), let keeps = number("net.link.ether.inet.max_age") else { return nil }
        return table.withUnsafeBytes { find(address, on: interface, in: $0, keeps: keeps, now: time(nil)) }
    }

    /// - Parameters:
    ///   - keeps: for so many seconds the system believes an answer.
    ///   - now: in seconds since 1970.
    static func find(
        _ address: UInt32, on interface: UInt32, in table: UnsafeRawBufferPointer, keeps: Int, now: Int
    ) -> Neighbour? {
        let header = MemoryLayout<rt_msghdr>.size
        var start = 0
        while start + header <= table.count {
            let entry = table.loadUnaligned(fromByteOffset: start, as: rt_msghdr.self)
            let length = Int(entry.rtm_msglen)
            guard length >= header, start + length <= table.count else { return nil }
            let rest = UnsafeRawBufferPointer(rebasing: table[start + header..<start + length])
            start += length
            // First comes its address, and then its hardware address.
            guard let first = rest.first, first >= 8, rest[1] == UInt8(AF_INET) else { continue }
            let link = (Int(first) + 3) & ~3
            guard rest.count >= link + 8, rest[link + 1] == UInt8(AF_LINK),
                  rest[4..<8].reduce(0, { $0 << 8 | UInt32($1) }) == address,
                  UInt32(rest.loadUnaligned(fromByteOffset: link + 2, as: UInt16.self)) == interface
            else { continue }
            let (name, size) = (Int(rest[link + 5]), Int(rest[link + 6]))
            let from = link + 8 + name
            // Without an end it was not learned, but is one of our own, or somebody has written it in.
            let left = Int(entry.rtm_rmx.rmx_expire) - now
            guard size == 6, rest.count >= from + size, entry.rtm_rmx.rmx_expire > 0, 0...keeps ~= left
            else { continue }
            let hardware = rest[from..<from + size].map { byte in
                (byte < 16 ? "0" : "") + String(byte, radix: 16)
            }.joined(separator: ":")
            return Neighbour(hardware: hardware, age: Int64(keeps - left) * 1_000_000_000)
        }
        return nil
    }

    private static func read() -> [UInt8]? {
        var what = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO]
        var size = 0
        guard sysctl(&what, UInt32(what.count), nil, &size, nil, 0) == 0 else { return nil }
        // Somebody may come into it right now.
        var table = [UInt8](repeating: 0, count: size + 4096)
        size = table.count
        guard sysctl(&what, UInt32(what.count), &table, &size, nil, 0) == 0 else { return nil }
        return Array(table[..<size])
    }

    private static func number(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 && value > 0 ? Int(value) : nil
    }
}
