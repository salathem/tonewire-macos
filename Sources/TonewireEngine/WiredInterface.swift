// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SystemConfiguration
import TonewireNet

/// A network interface for a cable. Audio never goes out over Wi-Fi, so nobody can choose that.
public struct WiredInterface: Hashable, Identifiable, Sendable {
    /// The name that the system uses, for example `en7`.
    public let id: String
    /// The one that the settings of macOS show, in the language of the user.
    public let title: String
    /// It has an address, so there is probably a cable in it.
    public let isConnected: Bool

    public init(id: String, title: String, isConnected: Bool) {
        self.id = id
        self.title = title
        self.isConnected = isConnected
    }

    /// Those with a cable come first. It takes the system several milliseconds to answer.
    public static func all() -> [WiredInterface] {
        let all = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return all.compactMap { one in
            // Bridges are left out too: nobody knows what is behind them.
            guard SCNetworkInterfaceGetInterfaceType(one) == kSCNetworkInterfaceTypeEthernet,
                  let name = SCNetworkInterfaceGetBSDName(one) as String?
            else { return nil }
            let title = SCNetworkInterfaceGetLocalizedDisplayName(one) as String? ?? name
            return WiredInterface(id: name, title: title, isConnected: NetworkPlace.now(name)?.address != nil)
        }.sorted { ($0.isConnected ? 0 : 1, $0.title, $0.id) < ($1.isConnected ? 0 : 1, $1.title, $1.id) }
    }

    /// The one that can only be meant. `nil`: the user has to choose.
    public static func obvious(in all: [WiredInterface]) -> WiredInterface? {
        let connected = all.filter(\.isConnected)
        return connected.count == 1 ? connected[0] : connected.isEmpty && all.count == 1 ? all[0] : nil
    }
}
