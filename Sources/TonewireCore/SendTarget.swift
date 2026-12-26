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
    /// How many routers a packet may pass, plus one. The socket and the description both take it from
    /// here, so that they always say the same (SPEC section 3).
    public let timeToLive: UInt8
    /// For announcements, never for audio.
    public let isForAnnouncements: Bool
    private let reserved: ClosedRange<UInt32>?

    /// `nil`: audio never goes there, or `timeToLive` is zero.
    ///
    /// `reserved` are the groups that belong to other devices in this installation, for example
    /// to a mixing console. There is no default on purpose: whoever sends must have thought about
    /// it, because two talkers on one group destroy each other's sound.
    ///
    /// With a `timeToLive` of 1 the packets stay in the local network. Networks with routers in
    /// between need more.
    public init?(group: UInt32, port: UInt16, reserved: ClosedRange<UInt32>?, timeToLive: UInt8 = 1) {
        guard timeToLive > 0 else { return nil }
        self.group = group
        self.port = port
        self.timeToLive = timeToLive
        self.reserved = reserved
        isForAnnouncements = false
        guard isAllowed else { return nil }
    }

    /// For announcements. Only tests use another `port`.
    public init(announcementsTo port: UInt16 = Self.announcementPort) {
        group = Self.announcementGroup
        self.port = port
        timeToLive = 255
        reserved = nil
        isForAnnouncements = true
    }

    /// Without asking whether that is allowed. Only tests use it, to see that nothing goes out all the same.
    init(unchecked group: UInt32, port: UInt16, reserved: ClosedRange<UInt32>? = nil) {
        self.group = group
        self.port = port
        self.reserved = reserved
        timeToLive = 1
        isForAnnouncements = false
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

    /// 239.69.0.0/16, where other AES67 devices have their streams too (SPEC section 3).
    public static let suggestedRange: ClosedRange<UInt32> = 0xEF45_0000...0xEF45_FFFF

    /// A random group from this range that is allowed. Some receivers only accept streams from their
    /// own range, so the user must be able to change it (SPEC section 3).
    ///
    /// Never one ending in 0 or 255: those often serve another purpose.
    /// `nil`: hardly anything in this range is allowed.
    public static func suggestion(
        in range: ClosedRange<UInt32> = Self.suggestedRange, reserved: ClosedRange<UInt32>?,
        using random: inout some RandomNumberGenerator
    ) -> UInt32? {
        for _ in 0..<1000 {
            let group = UInt32.random(in: range, using: &random)
            if isAllowed(group, reserved: reserved), (1...254).contains(group & 0xFF) { return group }
        }
        return nil
    }
}
