// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Where a talker may send at all. There are only two kinds: an allowed group for audio,
/// and the one address for announcements.
public struct SendTarget: Hashable, Sendable {
    /// Everybody on the network announces here: 239.255.255.255 (SPEC section 4).
    public static let announcementGroup: UInt32 = 0xEFFF_FFFF
    public static let announcementPort: UInt16 = 9875

    public let group: UInt32
    public let port: UInt16
    /// For announcements, never for audio.
    public let isForAnnouncements: Bool
    private let reserved: ClosedRange<UInt32>?

    /// `nil`: audio never goes there.
    ///
    /// `reserved` are the groups that belong to other devices in this installation, for example
    /// to a mixing console. There is no default on purpose: whoever sends must have thought about
    /// it, because two talkers on one group destroy each other's sound.
    public init?(group: UInt32, port: UInt16, reserved: ClosedRange<UInt32>?) {
        self.group = group
        self.port = port
        self.reserved = reserved
        isForAnnouncements = false
        guard isAllowed else { return nil }
    }

    /// For announcements. Only tests use another `port`.
    public init(announcementsTo port: UInt16 = Self.announcementPort) {
        group = Self.announcementGroup
        self.port = port
        reserved = nil
        isForAnnouncements = true
    }

    /// Ask again right before every single send.
    public var isAllowed: Bool {
        if isForAnnouncements { return group == Self.announcementGroup }
        return Self.isAllowed(group, reserved: reserved) && port > 1023 && port != Self.announcementPort
    }

    /// Only groups that never leave one's own network (239.x.x.x). Of those, 239.255.x.x is used
    /// by announcements and many others (SPEC section 3).
    public static func isAllowed(_ group: UInt32, reserved: ClosedRange<UInt32>?) -> Bool {
        group >> 24 == 239 && group >> 16 & 0xFF != 255 && reserved?.contains(group) != true
    }

    /// From 239.69.x.x, where other AES67 devices have their streams too (SPEC section 3).
    /// Never one ending in 0 or 255: those often serve another purpose.
    public static func suggestion(using random: inout some RandomNumberGenerator) -> UInt32 {
        let third = UInt32.random(in: 0...255, using: &random)
        let fourth = UInt32.random(in: 1...254, using: &random)
        return 239 << 24 | 69 << 16 | third << 8 | fourth
    }
}
