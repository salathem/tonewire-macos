// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireCore

/// A stream that a `StreamSender` should send.
public struct OwnStream: Hashable, Sendable {
    /// Rolled once and then stored. All numbers by which a listener finds it again follow from it.
    public let id: UInt64
    public let name: String
    /// `nil`: nothing may ever go to this address.
    public let target: SendTarget?
    /// L24 or L16, never anything else.
    public let format: SampleFormat
    public let channels: Int
    /// The highest version it was ever announced with (`SendingStatus.announcement`), if somebody has stored
    /// it. The next one is higher.
    ///
    /// It usually works without: the versions count the seconds since 1900. Only if the clock of the computer
    /// was turned back between two runs, listeners would otherwise take the new description for an old one.
    public let lastVersion: UInt64

    /// `nil`: we cannot send that. We can send L24 and L16 with 1 to 8 channels.
    ///
    /// `reserved` are the groups that belong to other devices in this installation, for example to a mixing
    /// console. There is no default on purpose, see `SendTarget`.
    public init?(
        id: UInt64, name: String, group: String, port: UInt16 = 5004, reserved: ClosedRange<UInt32>?,
        format: SampleFormat, channels: Int, timeToLive: UInt8 = 1, lastVersion: UInt64 = 0
    ) {
        guard [.l24, .l16].contains(format), (1...8).contains(channels) else { return nil }
        self.id = id
        self.name = name
        target = IPv4.number(group).flatMap {
            SendTarget(group: $0, port: port, reserved: reserved, timeToLive: timeToLive)
        }
        self.format = format
        self.channels = channels
        self.lastVersion = lastVersion
    }
}

/// Sends up to eight streams on one network interface, and announces them.
///
/// With a `NetworkClock` every stream is class S as long as there is one: its timestamps are those of the
/// network clock, and the announcement names it. Otherwise it is class F and follows the clock of this
/// computer (SPEC section 1). An app must tell the user which one it is, see `SendingStatus.pace`. It changes
/// by itself, and that never clicks. It never sends a network clock.
///
/// Before the first packet it listens for twelve seconds, whether somebody else sends or announces at this
/// address (SPEC section 3).
public final class StreamSender: Sendable {
    /// It takes no more streams at the same time.
    public static let limit = 8

    private struct Content {
        var transmission: Transmission?
        /// The one before, as long as it still runs.
        weak var previous: Transmission?
    }

    private let setup: Transmission.Setup
    private let content = Mutex(Content())

    /// Sends nothing until `begin` is called.
    ///
    /// - Parameters:
    ///   - interface: The name the system uses, for example `en7`. Never Wi-Fi: audio must not go out there as
    ///     multicast (SPEC section 3).
    ///   - permit: From the `NetworkWatch` of the same interface. **Nothing goes out in a network where
    ///     nobody has allowed it,** and in a new one nobody has.
    ///   - dscp: How urgent the network should take the packets, 0 to 63. 34 is usual for AES67, some networks
    ///     use other numbers (SPEC section 3).
    ///   - showsHardwareAddress: The announcement names the hardware address of the interface as our clock, as
    ///     IPMX requires. With `false` it only says that we have a clock of our own (SPEC section 4).
    ///   - clock: Follows this one whenever there is one. Start it yourself, before or after this. Several
    ///     senders may share it. `nil`: always our own clock.
    ///   - pace: As long as there is no network clock, the streams run as fast as this, for example like a
    ///     sound card. They are still class F: nobody else knows that clock. `nil`: like this computer.
    public convenience init(
        interface: String, permit: SendPermit, dscp: UInt8 = 34, showsHardwareAddress: Bool = true,
        clock: NetworkClock? = nil, pace: (any PaceSource)? = nil
    ) {
        self.init(Transmission.Setup(
            interface: interface, permit: permit, dscp: dscp, showsHardwareAddress: showsHardwareAddress,
            clock: clock, pace: pace))
    }

    init(_ setup: Transmission.Setup) { self.setup = setup }

    deinit { stop() }

    /// Returns at once. First it listens, and if nobody else is at this address, it sends. If something does
    /// not work, the status says so, and it keeps trying by itself. Also if somebody else is there: every
    /// thirty seconds it listens again, and as soon as nobody is there any more, it begins.
    ///
    /// The same `id` again, for example with another address: the one before fades out and ends.
    ///
    /// `false`: there are already eight others.
    @discardableResult public func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
        content.withLock { content in
            if let transmission = content.transmission { return transmission.begin(stream, from: source) }
            let new = Transmission(setup)
            content.transmission = new
            let works = new.begin(stream, from: source)
            new.start(after: content.previous)
            return works
        }
    }

    /// Fades out and withdraws the announcement. Returns at once; the source may still be called for a
    /// moment.
    public func end(_ id: UInt64) { content.withLock { $0.transmission }?.end(id) }

    /// Ends all streams. That takes about a tenth of a second. A program that quits earlier leaves its
    /// streams in the lists of others.
    public func stop() {
        content.withLock { content in
            guard let transmission = content.transmission else { return }
            transmission.stop()
            content.previous = transmission
            content.transmission = nil
        }
    }

    /// By `id`. What has ended is no longer in it. The lateness starts again after that.
    public var status: [UInt64: SendingStatus] { content.withLock { $0.transmission }?.status ?? [:] }
}

public enum SendingState: Equatable, Sendable {
    /// Nobody has allowed it in this network, or it is not certain yet which one it is. Nothing goes out. The
    /// `NetworkWatch` knows more.
    case notAllowed
    /// Whether somebody else is at this address. That takes twelve seconds.
    case listening
    case sending
    /// Somebody else sends or announces there, and this is their address. It only begins when they have gone.
    case taken(by: UInt32)
    /// Nothing may ever go there: it is no address for audio, or it is reserved (`SendTarget`).
    case targetNotAllowed
    /// Nothing goes out for now. As soon as it is possible, it goes on by itself.
    case problem(NetworkProblem)
}

/// Which clock sets the pace. As long as nothing is being sent, that is `own`.
public enum SendingPace: Equatable, Sendable {
    /// Class F: the clock of this computer.
    case own
    /// Class S: this network clock.
    case network(PTPClock)
    /// This one has stopped. It goes on at its last speed until there is one again. Others are told only
    /// after ten seconds, because it is often back at once.
    case networkLost(PTPClock)
}

/// What a `StreamSender` can say about a stream.
public struct SendingStatus: Equatable, Sendable {
    public var state: SendingState
    /// How late a packet went out at most since the last time somebody asked, in nanoseconds. It must stay
    /// below 17 ms and should stay below 1 ms (SPEC section 6).
    public var lateness: Int64
    /// What others were told about it last, with the version. Let the user copy its `sdp` as text, for
    /// devices that do not find the stream by themselves (SPEC section 4). `nil`: it has not been announced
    /// yet.
    public var announcement: OwnAnnouncement?
    /// Why others cannot find it, although it is being sent. `nil`: from our side everything is fine.
    public var announcementProblem: NetworkProblem?
    /// Which clock it follows.
    public var pace: SendingPace
    /// What did not go out in time, or not at all, since the stream began.
    public var gaps: SendingGaps
    /// So many packets have gone out. As long as it is `sending`, that rises a thousand times per second.
    public var packets: Int

    public init(
        state: SendingState, lateness: Int64 = 0, announcement: OwnAnnouncement? = nil,
        announcementProblem: NetworkProblem? = nil, pace: SendingPace = .own,
        gaps: SendingGaps = SendingGaps(), packets: Int = 0
    ) {
        self.state = state
        self.lateness = lateness
        self.announcement = announcement
        self.announcementProblem = announcementProblem
        self.pace = pace
        self.gaps = gaps
        self.packets = packets
    }
}

/// When this computer was too busy to send. Others may have heard it, but it was not the fault of the
/// network.
public struct SendingGaps: Equatable, Sendable {
    /// How often it stood still for more than 5 ms.
    public var stalls: Int
    /// For how long at most, in nanoseconds. Up to 100 ms, everything goes out afterwards. Whoever listens
    /// with a longer delay than that hears nothing of it.
    public var longestStall: Int64
    /// So many packets were too old and never went out.
    public var leftOut: Int
    /// The system had no room for so many. They never went out either.
    public var refused: Int

    public init(stalls: Int = 0, longestStall: Int64 = 0, leftOut: Int = 0, refused: Int = 0) {
        self.stalls = stalls
        self.longestStall = longestStall
        self.leftOut = leftOut
        self.refused = refused
    }
}
