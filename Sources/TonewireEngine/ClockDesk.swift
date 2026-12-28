// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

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
    /// `false`: nobody can recognise this network, so it is off again after the next change of the cable.
    var canBeRemembered: Bool { get }
    /// Where it is turned on, to give it back the next time.
    var networks: Set<String> { get }

    var status: ClockStatus { get }
}

public struct ClockStatus: Equatable, Sendable {
    public enum Source: Equatable, Sendable { case network, device, computer }
    /// What is with the device that somebody has chosen.
    public enum Device: Equatable, Sendable {
        case none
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
        /// The network does not work.
        case impossible
    }

    public var source: Source
    public var device: Device
    public var giving: Giving

    public init(source: Source = .computer, device: Device = .none, giving: Giving = .off) {
        (self.source, self.device, self.giving) = (source, device, giving)
    }
}

/// The same for the engine: it says where the clocks are needed. Only its one thread calls this.
protocol EngineClocks: Sendable {
    /// From now on at this interface. `nil`: nobody needs a clock any more.
    func use(_ interface: String?)
    /// Several times per second.
    func work(at now: Int64)
    /// The computer was asleep. What the network clock said before that is worth nothing any more.
    func wakeUp()
    /// What our card should follow. `nil`: everything runs with this computer, so nobody touches the card.
    func lead(at now: Int64) -> CardSteering.Source?
}

/// There is only the clock of this computer.
struct NoClocks: EngineClocks {
    func use(_: String?) {}
    func work(at _: Int64) {}
    func wakeUp() {}
    func lead(at _: Int64) -> CardSteering.Source? { nil }
}
