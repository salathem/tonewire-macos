// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// How late the sound comes because of this computer, in milliseconds. Less is faster, more is safer against
/// dropouts.
public enum SoundDelay {
    public static let sending = 3...100
    /// Longer than for what goes out: some devices send in bursts, and some places need the sound later on
    /// purpose.
    public static let receiving = 3...500
    public static let usual = 10

    static func inRange(_ delay: Int, _ range: ClosedRange<Int>) -> Int {
        min(max(delay, range.lowerBound), range.upperBound)
    }

    /// So many frames the card should give and take at once, so that these delays are possible at all. Larger
    /// blocks cost less, and a busy computer drops them less often.
    static func cardFrames(sending: Int, receiving: [Int]) -> Int {
        // What goes out waits until the block of the card is full, and then for its packet.
        let out = (Double(sending) - 1.9) * 48
        // What comes in has to be there before the card begins to play the block, and then for all of it.
        // That should take about half of the time, so that the other half is left for packets that are late.
        let into = receiving.map { Double($0) * 12.8 }
        let most = min(out, into.min() ?? .infinity)
        return [256, 128, 64].first { Double($0) <= most } ?? 32
    }

    /// How long the streams of a timeline may wait for each other without anybody hearing it. `delays`: of
    /// all streams on it, in milliseconds.
    static func timing(_ delays: [Int], cardFrames: Int) -> Receiver.Timing {
        let least = Double(delays.min() ?? usual)
        // Two blocks of the card, a packet and the filter.
        let needed = 2 * Double(cardFrames) / 48 + 1.45
        // Not all of the rest: while they wait, this computer may be late too.
        return Receiver.Timing(
            patience: Int64(max((least - needed) * 0.6, 0.5) * 1e6), closeness: Int64(min(5, least / 2) * 1e6)
        )
    }
}

/// Everything that somebody decides, once. Nothing else can be set.
///
/// Channel 1 of the card is always channel 1 of the first stream, and so on. Every eight channels are a
/// stream of their own, because no receiver has to understand more than that.
public struct Setup: Equatable, Sendable {
    /// What is wrong with it.
    public enum Problem: Equatable, Sendable {
        /// Empty, or longer than the sound card allows.
        case name
        case channels
        /// Nobody has chosen one.
        case interface
        /// One of the streams would go where audio never goes.
        case address
        case port
    }

    public static let sizes = [2, 4, 8, 16, 32, 64]
    public static let channelsPerStream = NetworkChannel.channelsPerSlot
    public static let usualPort: UInt16 = 5004
    /// In UTF-16 units, as the driver counts them.
    static let nameLimit = 64

    /// Rolled once. Others recognise the streams by it after a restart.
    public let id: UInt64
    /// Of the card, and of the stream.
    public var name: String
    public var channels: Int
    /// The name that the system uses, for example `en7`.
    public var interface: String
    /// The name that a person knows. As long as the interface is gone, nobody else can tell it.
    public var interfaceTitle: String
    /// Which adapter that is, whatever the system calls it, see `WiredInterface.hardware`. `nil`: nobody has
    /// looked yet.
    public var interfaceHardware: String?
    /// Where the first stream goes. The next one goes to the next address, and so on.
    public var firstGroup: UInt32
    public var port: UInt16
    /// `false`: this computer only listens. Nothing goes out, and the address waits until it is needed.
    public var sends: Bool
    /// For what goes out, and for all streams that come in and have none of their own. In milliseconds, see
    /// `SoundDelay`.
    public var sendDelay: Int { didSet { sendDelay = SoundDelay.inRange(sendDelay, SoundDelay.sending) } }
    public var receiveDelay: Int {
        didSet { receiveDelay = SoundDelay.inRange(receiveDelay, SoundDelay.receiving) }
    }

    public init(
        id: UInt64, name: String, channels: Int, interface: String, interfaceTitle: String = "",
        interfaceHardware: String? = nil, firstGroup: UInt32,
        port: UInt16 = usualPort, sends: Bool = true,
        sendDelay: Int = SoundDelay.usual, receiveDelay: Int = SoundDelay.usual
    ) {
        self.id = id
        self.name = name
        self.channels = channels
        self.interface = interface
        self.interfaceTitle = interfaceTitle
        self.interfaceHardware = interfaceHardware
        self.firstGroup = firstGroup
        self.port = port
        self.sends = sends
        self.sendDelay = SoundDelay.inRange(sendDelay, SoundDelay.sending)
        self.receiveDelay = SoundDelay.inRange(receiveDelay, SoundDelay.receiving)
    }

    /// The streams and the card stay as they are. Whatever is different does not interrupt them.
    func isSameWork(as other: Setup) -> Bool {
        var copy = other
        (copy.sendDelay, copy.receiveDelay) = (sendDelay, receiveDelay)
        (copy.interfaceTitle, copy.interfaceHardware) = (interfaceTitle, interfaceHardware)
        return copy == self
    }

    /// `nil`: it can be used.
    public var problem: Problem? {
        let isPlain = !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
        if !isPlain || name.allSatisfy(\.isWhitespace) || name.utf16.count > Self.nameLimit { return .name }
        if !Self.sizes.contains(channels) { return .channels }
        if interface.isEmpty { return .interface }
        if !groups.allSatisfy(Self.isUsable) { return .address }
        // The port alone can also be wrong, for example that of the announcements.
        return SendTarget(group: firstGroup, port: port, reserved: nil) == nil ? .port : nil
    }

    /// Those ending in 0 or 255 often serve another purpose.
    private static func isUsable(_ group: UInt32) -> Bool {
        SendTarget.isAllowed(group, reserved: nil) && (1...254).contains(group & 0xFF)
    }

    // MARK: - The streams

    public var streamCount: Int { (channels + Self.channelsPerStream - 1) / Self.channelsPerStream }
    public var groups: [UInt32] { (0..<streamCount).map { firstGroup &+ UInt32($0) } }

    /// One of our own streams goes there. Whoever took it back in would hear himself.
    func isOwn(_ group: UInt32?, _ port: UInt16) -> Bool {
        sends && port == self.port && group.map(groups.contains) == true
    }

    /// One stream has the name of the card. Several also say which channels they bring.
    public func streamName(_ slot: Int) -> String {
        guard streamCount > 1 else { return name }
        let first = slot * Self.channelsPerStream + 1
        return "\(name) \(first)–\(min(channels, first + Self.channelsPerStream - 1))"
    }

    /// The number of a session is half the `id`, so that of the next stream is two more.
    func streamID(_ slot: Int) -> UInt64 { id &+ 2 * UInt64(slot) }

    /// `lastVersion`: the highest one that was ever announced, see `OwnStream`.
    func streams(lastVersion: UInt64) -> [OwnStream] {
        groups.enumerated().compactMap { slot, group in
            // Nobody knows here which groups belong to other devices. So the address comes from a range that
            // is usual for this, and before it begins, the sender listens whether somebody is there.
            OwnStream(
                id: streamID(slot), name: streamName(slot), group: IPv4.text(group), port: port,
                reserved: nil,
                format: .l24, channels: min(Self.channelsPerStream, channels - slot * Self.channelsPerStream),
                lastVersion: lastVersion)
        }
    }

    // MARK: - Rolling

    /// From the range that AES67 devices usually share. There is room for all streams that a setup can ever
    /// have, so the first address stays when somebody needs more channels.
    public static func randomGroup(using random: inout some RandomNumberGenerator) -> UInt32 {
        let most = UInt32(sizes.max()! / channelsPerStream)
        while true {
            guard let group = SendTarget.suggestion(reserved: nil, using: &random) else { continue }
            if group & 0xFF <= 255 - most { return group }
        }
    }

    public static func randomGroup() -> UInt32 {
        var random = SystemRandomNumberGenerator()
        return randomGroup(using: &random)
    }

    /// Whether the address is from that range. Another one may belong to somebody.
    public var hasUsualAddress: Bool { groups.allSatisfy(SendTarget.suggestedRange.contains) }
}

/// The file is written so that a person can read it. Whatever is wrong in it makes all of it invalid.
extension Setup: Codable {
    private enum Key: String, CodingKey {
        case format, id, name, channels, interface, interfaceTitle, interfaceHardware, address, port, sends,
            sendDelay, receiveDelay
    }

    /// Version 0.1 reads this too, and takes no notice of what it does not know. It always sends.
    private static let format = 1

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        func wrong(_ key: Key) -> DecodingError {
            .dataCorruptedError(forKey: key, in: values, debugDescription: "This cannot be used")
        }
        guard try values.decode(Int.self, forKey: .format) == Self.format else { throw wrong(.format) }
        guard let group = IPv4.number(try values.decode(String.self, forKey: .address)) else {
            throw wrong(.address)
        }
        self.init(
            id: try values.decode(UInt64.self, forKey: .id),
            name: try values.decode(String.self, forKey: .name),
            channels: try values.decode(Int.self, forKey: .channels),
            interface: try values.decode(String.self, forKey: .interface),
            interfaceTitle: try values.decodeIfPresent(String.self, forKey: .interfaceTitle) ?? "",
            interfaceHardware: try values.decodeIfPresent(String.self, forKey: .interfaceHardware),
            firstGroup: group,
            port: try values.decode(UInt16.self, forKey: .port),
            sends: try values.decodeIfPresent(Bool.self, forKey: .sends) ?? true,
            sendDelay: try values.decodeIfPresent(Int.self, forKey: .sendDelay) ?? SoundDelay.usual,
            receiveDelay: try values.decodeIfPresent(Int.self, forKey: .receiveDelay) ?? SoundDelay.usual)
        guard problem == nil else { throw wrong(.format) }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(Self.format, forKey: .format)
        try values.encode(id, forKey: .id)
        try values.encode(name, forKey: .name)
        try values.encode(channels, forKey: .channels)
        try values.encode(interface, forKey: .interface)
        try values.encode(interfaceTitle, forKey: .interfaceTitle)
        try values.encodeIfPresent(interfaceHardware, forKey: .interfaceHardware)
        try values.encode(IPv4.text(firstGroup), forKey: .address)
        try values.encode(port, forKey: .port)
        // Whoever changes nothing should find the same file as before.
        if !sends { try values.encode(sends, forKey: .sends) }
        if sendDelay != SoundDelay.usual { try values.encode(sendDelay, forKey: .sendDelay) }
        if receiveDelay != SoundDelay.usual { try values.encode(receiveDelay, forKey: .receiveDelay) }
    }
}
