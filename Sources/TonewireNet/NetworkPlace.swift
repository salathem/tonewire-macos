// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// Where we are on the network right now: an interface, and our IPv4 address there. With the cable in
/// another network it is another address.
public struct NetworkPlace: Equatable, Sendable {
    /// The number the system gives it. It may be another one after the adapter was unplugged.
    public let interface: UInt32
    /// `nil`: it has none, probably because there is no cable in it.
    public let address: UInt32?

    public init(interface: UInt32, address: UInt32?) {
        self.interface = interface
        self.address = address
    }

    /// `name` is the one the system uses, for example `en7`. `nil`: there is no such interface.
    public static func now(_ name: String) -> NetworkPlace? {
        let interface = if_nametoindex(name)
        return interface == 0 ? nil : NetworkPlace(interface: interface, address: address(of: name))
    }

    private static func address(of name: String) -> UInt32? {
        entry(of: name, family: AF_INET) { address in
            address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
        }
    }

    /// What the system knows about an interface that is switched on, as an address of this family. `nil`: it
    /// has none.
    static func entry<T>(of name: String, family: Int32, _ read: (UnsafeMutablePointer<sockaddr>) -> T?) -> T? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard String(cString: entry.ifa_name) == name, entry.ifa_flags & UInt32(IFF_UP) != 0,
                  let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(family)
            else { continue }
            return read(address)
        }
        return nil
    }
}
