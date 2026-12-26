// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import SystemConfiguration
import TonewireCore

/// Where a sender is right now, and which network port it uses there.
struct SendPlace: Equatable, Sendable {
    /// The number the system gives the interface.
    let interface: UInt32
    /// `nil`: it has none, probably because there is no cable in it.
    let address: UInt32?
    /// `nil`: it has none, like the loopback interface.
    let hardwareAddress: MACAddress?

    /// `nil`: there is no such interface.
    @Sendable static func now(_ name: String) -> SendPlace? {
        guard let place = NetworkPlace.now(name) else { return nil }
        return SendPlace(
            interface: place.interface, address: place.address, hardwareAddress: hardwareAddress(of: name))
    }

    static func hardwareAddress(of name: String) -> MACAddress? {
        NetworkPlace.entry(of: name, family: AF_LINK) { address in
            // First comes the name of the interface, and right after it the address.
            let (header, bytes) = address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) {
                (Int($0.pointee.sdl_nlen), Int($0.pointee.sdl_alen))
            }
            let start = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data)! + header
            return MACAddress(UnsafeRawBufferPointer(start: UnsafeRawPointer(address) + start, count: bytes))
        }
    }

    /// Audio must never go out over Wi-Fi as multicast (SPEC section 3).
    ///
    /// Only `true` if the system says for certain that it is Wi-Fi. Adapters call themselves many things, and
    /// a bridge does not say what is behind it. It takes the system several milliseconds to answer.
    @Sendable static func isWiFi(_ name: String) -> Bool {
        let all = SCNetworkInterfaceCopyAll()
        guard let name = CFStringCreateWithCString(nil, name, CFStringBuiltInEncodings.UTF8.rawValue)
        else { return false }
        return (0..<CFArrayGetCount(all)).contains { i in
            let one = unsafeBitCast(CFArrayGetValueAtIndex(all, i), to: SCNetworkInterface.self)
            guard let itsName = SCNetworkInterfaceGetBSDName(one), CFEqual(itsName, name),
                  let kind = SCNetworkInterfaceGetInterfaceType(one)
            else { return false }
            return CFEqual(kind, kSCNetworkInterfaceTypeIEEE80211)
        }
    }
}
