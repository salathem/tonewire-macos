// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// In which network a program was when it ended, for the one that begins right after it. It is worth nothing
/// after a minute, after a sleep or after a start of the computer, see `NetworkRules.resume`.
public struct LeftPlace: Codable, Equatable, Sendable {
    var interface: String
    /// Of a `KnownNetwork`.
    var network: String
    /// Ours.
    var address: UInt32
    /// On the `HostClock`, and how long the computer had slept until then.
    var time: Int64
    var slept: Int64
    /// Every start of the computer has another one.
    var boot: String
    /// It is another one as soon as something has changed about the interface. `nil`: nobody knows.
    var link: String?

    static let boot: @Sendable () -> String? = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var text = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &text, &size, nil, 0) == 0 else { return nil }
        return String(decoding: text.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// An interface gets a new number whenever its adapter is plugged in. And the system remembers when it has
    /// last changed something about it.
    static let link: @Sendable (_ interface: String) -> String? = { interface in
        let number = if_nametoindex(interface)
        guard number > 0 else { return nil }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var next = list
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard entry.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK),
                  String(cString: entry.ifa_name) == interface, let data = entry.ifa_data
            else { continue }
            let change = data.load(as: if_data.self).ifi_lastchange
            return "\(number) \(change.tv_sec).\(change.tv_usec)"
        }
        return nil
    }
}
