// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// A stream from the network that somebody has chosen, and where it lies on the card.
///
/// It keeps its place until somebody removes it, also if its device is switched off. So a program that
/// records always finds the same sound at the same inputs.
public struct IncomingStream: Equatable, Sendable, Identifiable {
    /// What its announcement said besides that, if there was one. A listener needs it to recognise the
    /// packets.
    public struct Announced: Equatable, Sendable {
        public var payloadType: UInt8
        /// The address that the announcement names as its source.
        public var source: UInt32
        /// It offers no other format.
        public var isOnlyFormat: Bool
        /// The network clock it follows, as its device names it. `nil`: none.
        public var clock: String?
        /// Which stream it is. So it is found again if everything else has changed. `nil`: its device does
        /// not say.
        public var identity: Announcement.Identity?
    }

    /// 0 to 7. Two never have the same one at the same time.
    public let slot: Int
    public var name: String
    public var group: UInt32
    public var port: UInt16
    public var format: SampleFormat
    public let channels: Int
    /// `nil`: entered by hand.
    public var announced: Announced?
    /// Where its first channel lies. The first input of the card is 1.
    public let firstInput: Int
    /// In milliseconds, see `SoundDelay`. `nil`: like all others. Only those that are like all others stay
    /// together to the frame.
    public var delay: Int?

    public var id: Int { slot }
    public var inputs: ClosedRange<Int> { firstInput...firstInput + channels - 1 }
    /// So many of them this card has.
    func room(on card: Int) -> Int { min(channels, max(0, card - firstInput + 1)) }

    /// `nil`: nobody could ever play that.
    var wanted: WantedStream? {
        let address = IPv4.text(group)
        let expected = if let announced {
            ExpectedStream(
                Announcement.Stream(
                    name: name, group: address, port: port, channels: channels, rate: FrameTime.rate,
                    format: format, payloadType: announced.payloadType,
                    offeredFormats: announced.isOnlyFormat ? 1 : 2),
                announcedBy: announced.source)
        } else { ExpectedStream(format: format, channels: channels) }
        return expected.map { WantedStream(slot: slot, group: address, port: port, expected: $0) }
    }

    func isSameSound(as other: Announcement.Stream) -> Bool {
        other.channels == channels && other.format == format && other.rate == FrameTime.rate
    }
}

extension IncomingStream.Announced {
    init(_ entry: AnnouncementList.Entry) {
        self.init(
            payloadType: entry.stream.payloadType, source: entry.source,
            isOnlyFormat: entry.stream.offeredFormats == 1, clock: entry.stream.clock,
            identity: entry.identity)
    }
}

/// Everything that somebody has chosen to hear.
public struct Incoming: Equatable, Sendable {
    /// Why a stream cannot be taken.
    public enum Refusal: Error, Equatable, Sendable {
        /// No audio can come from there.
        case address
        /// It is one of those that we send ourselves.
        case own
        case alreadyThere
        /// It has so many frames per second, and not 48 000.
        case rate(Int)
        /// It has another format, with this name.
        case format(String)
        /// It has so many channels. We can take 8 at most.
        case channels(Int)
        /// So many inputs next to each other are still free.
        case noInputs(free: Int)
        /// We cannot take more at the same time.
        case tooMany
    }

    /// We cannot take more at the same time.
    public static let limit = Receiver.slots
    public static let channelLimit = NetworkChannel.channelsPerSlot

    /// By their inputs.
    public private(set) var streams: [IncomingStream]

    public init() { streams = [] }

    // MARK: - Room

    /// The first free inputs of a card that are next to each other. `nil`: there are not so many.
    func freeInputs(_ count: Int, on card: Int) -> ClosedRange<Int>? {
        var first = 1
        for stream in streams {
            if stream.firstInput - first >= count { break }
            first = max(first, stream.inputs.upperBound + 1)
        }
        return first + count - 1 <= card ? first...first + count - 1 : nil
    }

    /// So many are free next to each other.
    private func freeInputs(on card: Int) -> Int {
        (0...card).last { $0 == 0 || freeInputs($0, on: card) != nil } ?? 0
    }

    // MARK: - Choosing

    /// Why nobody could ever play such a stream.
    static func refusal(_ stream: Announcement.Stream) -> Refusal? {
        guard IPv4.isMulticast(stream.group), IPv4.number(stream.group) != SendTarget.announcementGroup,
              stream.port > 0
        else { return .address }
        if stream.rate != FrameTime.rate { return .rate(stream.rate) }
        guard [.l24, .l16].contains(stream.format) else { return .format(stream.format.name) }
        return (1...channelLimit).contains(stream.channels) ? nil : .channels(stream.channels)
    }

    /// Where it would lie. It throws the reason if it cannot be taken.
    func place(_ stream: Announcement.Stream, _ setup: Setup) throws(Refusal) -> ClosedRange<Int> {
        let refusal = Self.refusal(stream)
        if refusal == .address { throw .address }
        let group = IPv4.number(stream.group)
        if setup.isOwn(group, stream.port) { throw .own }
        if streams.contains(where: { $0.group == group && $0.port == stream.port }) { throw .alreadyThere }
        if let refusal { throw refusal }
        if streams.count >= Self.limit { throw .tooMany }
        if let free = freeInputs(stream.channels, on: setup.channels) { return free }
        throw .noInputs(free: freeInputs(on: setup.channels))
    }

    /// One that a `StreamFinder` has found. It takes the next free inputs.
    mutating func add(_ found: AnnouncementList.Entry, _ setup: Setup) throws(Refusal) {
        let place = try place(found.stream, setup)
        add(found.stream, at: place, IncomingStream.Announced(found))
    }

    /// One that somebody has entered by hand, because it is not announced.
    mutating func add(
        _ name: String, group: String, port: UInt16, format: SampleFormat, channels: Int, _ setup: Setup
    ) throws(Refusal) {
        let stream = Announcement.Stream(
            name: name.isEmpty ? group : name, group: group, port: port, channels: channels,
            rate: FrameTime.rate,
            format: format, payloadType: 0)
        add(stream, at: try place(stream, setup), nil)
    }

    private mutating func add(
        _ stream: Announcement.Stream, at place: ClosedRange<Int>, _ announced: IncomingStream.Announced?
    ) {
        guard let slot = (0..<Self.limit).first(where: { slot in !streams.contains { $0.slot == slot } }),
              let group = IPv4.number(stream.group)
        else { return }
        streams.append(IncomingStream(
            slot: slot, name: stream.name, group: group, port: stream.port, format: stream.format,
            channels: stream.channels, announced: announced, firstInput: place.lowerBound))
        streams.sort { $0.firstInput < $1.firstInput }
    }

    /// All others keep their inputs.
    mutating func remove(_ slot: Int) { streams.removeAll { $0.slot == slot } }

    /// `nil`: like all others from now on.
    mutating func change(delay: Int?, of slot: Int) {
        guard let i = streams.firstIndex(where: { $0.slot == slot }) else { return }
        streams[i].delay = delay.map { SoundDelay.inRange($0, SoundDelay.receiving) }
    }

    /// The same stream as its device describes it now. That may be another sound, and somewhere else. It
    /// keeps its first input if the channels have room there, otherwise it takes the next free ones. It
    /// throws the reason if it cannot be played. All others stay where they are.
    func adapted(
        _ stream: IncomingStream, to entry: AnnouncementList.Entry, on card: Int
    ) throws(Refusal) -> IncomingStream {
        if let refusal = Self.refusal(entry.stream) { throw refusal }
        guard let group = IPv4.number(entry.stream.group) else { throw .address }
        var others = self
        others.remove(stream.slot)
        let channels = entry.stream.channels
        let next = others.streams.first { $0.firstInput > stream.firstInput }?.firstInput ?? .max
        let hasRoom = channels <= min(next - 1, card) - stream.firstInput + 1
        let free = channels == stream.channels || hasRoom ? nil : others.freeInputs(channels, on: card)
        guard channels == stream.channels || hasRoom || free != nil else {
            throw .noInputs(free: others.freeInputs(on: card))
        }
        return IncomingStream(
            slot: stream.slot, name: entry.stream.name, group: group, port: entry.stream.port,
            format: entry.stream.format, channels: channels, announced: IncomingStream.Announced(entry),
            firstInput: free?.lowerBound ?? stream.firstInput, delay: stream.delay)
    }

    /// `old`: as it was when somebody found out that it is another one now. If it has changed or gone since
    /// then, or if somebody else has taken its inputs, nothing happens.
    mutating func replace(_ old: IncomingStream, with new: IncomingStream) {
        guard let i = streams.firstIndex(of: old) else { return }
        var others = streams
        others.remove(at: i)
        guard !others.contains(where: { other in
            other.inputs.overlaps(new.inputs) || other.group == new.group && other.port == new.port
        }) else { return }
        streams[i] = new
        streams.sort { $0.firstInput < $1.firstInput }
    }

    // MARK: - The list to choose from

    /// Everything that is being announced, and what we could do with it. Our own streams are not in it.
    public func choices(in found: [AnnouncementList.Entry], _ setup: Setup) -> [FoundStream] {
        found.compactMap { entry in
            let group = IPv4.number(entry.stream.group)
            guard !setup.isOwn(group, entry.stream.port) else { return nil }
            if let old = streams.first(where: { $0.group == group && $0.port == entry.stream.port }) {
                return FoundStream(entry: entry, state: .taken(old.inputs))
            }
            do throws(Refusal) {
                return FoundStream(entry: entry, state: .free(try place(entry.stream, setup)))
            } catch { return FoundStream(entry: entry, state: .refused(error)) }
        }
    }
}

/// A stream that somebody could choose.
public struct FoundStream: Equatable, Sendable, Identifiable {
    public enum State: Equatable, Sendable {
        /// On these inputs it would lie.
        case free(ClosedRange<Int>)
        /// Somebody has already chosen it.
        case taken(ClosedRange<Int>)
        case refused(Incoming.Refusal)
    }

    public var entry: AnnouncementList.Entry
    public var state: State

    public var id: String { "\(entry.stream.group):\(entry.stream.port)" }
}

// MARK: - The file

/// Written so that a person can read it, like the setup. It has a file of its own, which version 0.1 does not
/// know. So nothing in it gets lost if somebody uses that one for a while.
extension Incoming: Codable {
    private enum Key: String, CodingKey { case format, streams }
    private static let format = 1

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        func wrong(_ key: Key) -> DecodingError {
            .dataCorruptedError(forKey: key, in: values, debugDescription: "This cannot be used")
        }
        guard try values.decode(Int.self, forKey: .format) == Self.format else { throw wrong(.format) }
        streams = try values.decode([IncomingStream].self, forKey: .streams).sorted {
            $0.firstInput < $1.firstInput
        }
        // Two in the same place or from the same address would be mixed up.
        let areApart = zip(streams, streams.dropFirst()).allSatisfy { $0.inputs.upperBound < $1.firstInput }
        guard areApart, Set(streams.map(\.slot)).count == streams.count,
            Set(streams.map { [$0.group, UInt32($0.port)] }).count == streams.count,
            streams.allSatisfy({ stream in
                (0..<Self.limit).contains(stream.slot) && stream.wanted != nil && stream.port > 0
                    && stream.inputs.upperBound <= Setup.sizes.max()!
                    && IPv4.isMulticast(IPv4.text(stream.group))
                    && stream.group != SendTarget.announcementGroup
            })
        else { throw wrong(.streams) }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(Self.format, forKey: .format)
        try values.encode(streams, forKey: .streams)
    }
}

extension IncomingStream: Codable {
    private enum Key: String, CodingKey {
        case slot, name, address, port, encoding, channels, firstInput, delay
        case payloadType, source, isOnlyFormat, clock, session, origin
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        func wrong(_ key: Key) -> DecodingError {
            .dataCorruptedError(forKey: key, in: values, debugDescription: "This cannot be used")
        }
        func address(_ key: Key) throws -> UInt32 {
            guard let number = IPv4.number(try values.decode(String.self, forKey: key)) else {
                throw wrong(key)
            }
            return number
        }
        slot = try values.decode(Int.self, forKey: .slot)
        name = try values.decode(String.self, forKey: .name)
        group = try address(.address)
        port = try values.decode(UInt16.self, forKey: .port)
        format = SampleFormat(name: try values.decode(String.self, forKey: .encoding))
        channels = try values.decode(Int.self, forKey: .channels)
        firstInput = try values.decode(Int.self, forKey: .firstInput)
        delay = try values.decodeIfPresent(Int.self, forKey: .delay).map {
            SoundDelay.inRange($0, SoundDelay.receiving)
        }
        announced = nil
        if let payloadType = try values.decodeIfPresent(UInt8.self, forKey: .payloadType) {
            let origin = try values.decodeIfPresent(String.self, forKey: .origin) ?? ""
            announced = Announced(
                payloadType: payloadType, source: try address(.source),
                isOnlyFormat: try values.decode(Bool.self, forKey: .isOnlyFormat),
                clock: try values.decodeIfPresent(String.self, forKey: .clock),
                identity: try values.decodeIfPresent(UInt64.self, forKey: .session).map {
                    Announcement.Identity(session: $0, origin: origin)
                })
        }
        guard (1...Incoming.channelLimit).contains(channels) else { throw wrong(.channels) }
        guard (1...Setup.sizes.max()!).contains(firstInput) else { throw wrong(.firstInput) }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Key.self)
        try values.encode(slot, forKey: .slot)
        try values.encode(name, forKey: .name)
        try values.encode(IPv4.text(group), forKey: .address)
        try values.encode(port, forKey: .port)
        try values.encode(format.name, forKey: .encoding)
        try values.encode(channels, forKey: .channels)
        try values.encode(firstInput, forKey: .firstInput)
        try values.encodeIfPresent(delay, forKey: .delay)
        guard let announced else { return }
        try values.encode(announced.payloadType, forKey: .payloadType)
        try values.encode(IPv4.text(announced.source), forKey: .source)
        try values.encode(announced.isOnlyFormat, forKey: .isOnlyFormat)
        try values.encodeIfPresent(announced.clock, forKey: .clock)
        try values.encodeIfPresent(announced.identity?.session, forKey: .session)
        try values.encodeIfPresent(announced.identity?.origin, forKey: .origin)
    }
}
