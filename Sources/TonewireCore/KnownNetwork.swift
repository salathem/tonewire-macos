// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// A network in which this computer has been, and what somebody has decided there. Sound must not follow the
/// computer into the next network by itself (SPEC section 3), and leading a clock even less (section 7).
///
/// Store the list as it is. **If it cannot be read, take an empty one:** then nothing is allowed anywhere.
public struct KnownNetwork: Codable, Equatable, Identifiable, Sendable {
    /// Made of the router, or without one of our own address. Nobody can read either of them in it.
    public let id: String
    /// `false`: it can only be recognised by our own address, so the answer counts for every network without
    /// a router in which this computer has the same one. Tell the user.
    public let hasRouter: Bool
    /// For people, for example `192.0.2.0/24`. Empty: version 0.3.0 has stored it, and it was not seen since.
    public internal(set) var range: String
    /// In seconds since 1970.
    public internal(set) var lastSeen: Int64
    /// Whether sound may go out there. `nil`: nobody has answered yet.
    public var sends: Bool?
    /// Whether this computer may lead its clock.
    public var givesClock: Bool

    public init(
        id: String, hasRouter: Bool, range: String, lastSeen: Int64, sends: Bool? = nil,
        givesClock: Bool = false
    ) {
        self.id = id
        self.hasRouter = hasRouter
        self.range = range
        self.lastSeen = lastSeen
        self.sends = sends
        self.givesClock = givesClock
    }

    /// Whether a computer with this address could be in it. If nobody knows its range, that is possible too.
    func mayContain(_ address: UInt32) -> Bool {
        let parts = range.split(separator: "/")
        guard parts.count == 2, let first = IPv4.number(String(parts[0])), let bits = Int(parts[1]),
              (1...32).contains(bits)
        else { return true }
        return (address ^ first) >> UInt32(32 - bits) == 0
    }

    /// Version 0.3.0 only remembered where it may lead the clock, and only networks with a router.
    public static func from030(_ ids: Set<String>) -> [KnownNetwork] {
        ids.sorted().map { KnownNetwork(id: $0, hasRouter: true, range: "", lastSeen: 0, givesClock: true) }
    }
}
