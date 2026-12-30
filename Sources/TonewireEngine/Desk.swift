// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// Where the clock comes from, and whether this computer gives it to its network. This is all that the window
/// needs to know about it.
///
/// Another clock in the network always counts first, then the device that somebody has chosen, then this
/// computer.
public protocol ClockDesk: AnyObject, Sendable {
    /// Everything that has a clock of its own that one can follow. Returns at once.
    var devices: [SoundDevice] { get }
    /// `nil`: none. It never chooses one by itself, and never takes another one instead.
    var followed: String? { get }
    func follow(_ id: String?)

    /// Somebody has turned it on in the network where we are now.
    var isGiving: Bool { get }
    /// Turns it on or off in the network at this interface. The engine may only just be changing to it, so
    /// that takes a moment.
    func give(_ isOn: Bool, on interface: String)
    /// Once `true` if there was no network for which it could be turned on.
    func takeRefusal() -> Bool

    var status: ClockStatus { get }
}

/// In which network this computer is, and whether sound may go out there. **In a new one nothing goes out
/// until somebody has answered.**
public protocol NetworkDesk: AnyObject, Sendable {
    /// `nil`: nothing is set up, or it is only just changing to another interface.
    var place: NetworkWatch.Status? { get }
    /// All that somebody has answered so far, and the one where we are.
    var networks: [KnownNetwork] { get }

    /// In the network where we are now, from now on. `false`: there is none, so nothing was decided.
    @discardableResult func answer(sends: Bool) -> Bool
    /// Somebody has set it up for this interface, and wants to send. The network there may not be known yet.
    func approve(_ approval: Approval, on interface: String)
    /// Somebody has edited the list.
    func replace(_ networks: [KnownNetwork])
    /// `false`: this computer sends in every network at once, unless somebody has said no there.
    var asksFirst: Bool { get set }
    /// Once `true` if an answer could not be stored. It only counts until the app ends then.
    func takeStoreFailure() -> Bool
}

/// What somebody means who says «Done» in the settings, and wants to send.
public enum Approval: Equatable, Sendable {
    /// He has turned it on right there. Also if he has said no in this network before.
    case turnedOn
    /// He has chosen another interface, or sets it up for the first time. That is an answer for a new
    /// network, but it makes no yes out of a no.
    case ifNobodyHasAnswered
}

public struct ClockStatus: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case network, device, computer }
    /// What is with the device that somebody has chosen.
    public enum Device: Equatable, Sendable {
        case none
        /// Somebody has just chosen it. It takes at least four seconds until its speed is known.
        case measuring
        case fine
        /// It is not there. As soon as it is, it goes on by itself.
        case missing
        /// It does not work, with the number of Core Audio.
        case failed(Int32)
    }
    public enum Giving: Equatable, Sendable {
        case off
        /// It first listens whether there is another clock.
        case listening
        case giving
        /// Another device already does.
        case notNeeded
        /// The network does not work, or nothing may go out there.
        case impossible
    }

    public var source: Source
    public var device: Device
    public var giving: Giving
    /// Another program has the ports of the network clock for itself alone, so nobody can listen to it.
    public var isBlocked: Bool

    public init(
        source: Source = .computer, device: Device = .none, giving: Giving = .off, isBlocked: Bool = false
    ) {
        (self.source, self.device, self.giving, self.isBlocked) = (source, device, giving, isBlocked)
    }
}

/// The same for the engine: it says where all of that is needed. Only its one thread calls this.
protocol EngineDesk: Sendable {
    /// `changed` is called on any thread whenever `place` is different. Too often does no harm.
    func watch(_ changed: @escaping @Sendable () -> Void)
    /// From now on at this interface. `nil`: nobody needs a network any more.
    func use(_ interface: String?)
    /// Whether somebody wants to send at all. If not, nobody has to be asked.
    func wantToSend(_ yes: Bool)
    /// Several times per second.
    func work(at now: Int64)
    var place: NetworkWatch.Status? { get }
    /// The cable is in, but for so long nobody has given this computer an address that somebody should know.
    func lacksAddress(at now: Int64) -> Bool
    /// What our card should follow. `nil`: everything runs with this computer, so nobody touches the card.
    func lead(at now: Int64) -> CardSteering.Source?

    var asksFirst: Bool { get }
    /// Our own address there. `nil`: there is none.
    var address: UInt32? { get }
    var clock: NetworkClock.Status { get }
    /// When any clock last said something. `nil`: never.
    var clockHeard: Int64? { get }
    /// The clock begins anew. Nobody hears that.
    func reopenClock()
}

/// There is only the clock of this computer, and nobody says anything about a network.
struct NoDesk: EngineDesk {
    func watch(_: @escaping @Sendable () -> Void) {}
    func use(_: String?) {}
    func wantToSend(_: Bool) {}
    func work(at _: Int64) {}
    var place: NetworkWatch.Status? { nil }
    func lacksAddress(at _: Int64) -> Bool { false }
    func lead(at _: Int64) -> CardSteering.Source? { nil }
    var asksFirst: Bool { true }
    var address: UInt32? { nil }
    var clock: NetworkClock.Status { .searching }
    var clockHeard: Int64? { nil }
    func reopenClock() {}
}
