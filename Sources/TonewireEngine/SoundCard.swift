// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore

/// The two ways through the card. Each of them is opened alone, so that the one never disturbs the other.
public enum CardSide: Sendable, CaseIterable {
    /// What programs play into the card comes to us, and goes into the network.
    case toNetwork
    /// What comes from the network goes to the inputs of the card, where programs record it.
    case fromNetwork
}

/// The sound card "Tonewire", as the engine sees it: from behind. `TonewireCard` is the real one.
///
/// Only one thread uses it, except `blocks`. Any call may take long, if the audio system is busy.
public protocol SoundCard: Sendable {
    /// From now on `changed` is called whenever something could be different, on any thread. Too often does
    /// no harm.
    func watch(_ changed: @escaping @Sendable () -> Void)

    /// How everything is right now.
    func look() -> CardState

    /// Asks the driver for so many channels, and for this name. That takes a moment: look again.
    ///
    /// **With another name the card goes away for half a second.** Programs that use it lose it, and macOS
    /// may take another one for its output. `nil`: the name stays as it is.
    func configure(name: String?, channels: Int)

    /// macOS asks the user whether we may take the sound. The answer shows in `look`. Only `toNetwork` needs
    /// it, and only if the sound comes through a microphone, see `CardState.way`.
    func askForPermission()

    /// Takes the sound from now on. If this side was open, it is closed first. `frames`: so many should come
    /// at once, but it also works with others.
    func open(channels: Int, frames: Int, into toNetwork: CardToNetwork) throws(CardFailure)
    /// Gives this sound to the inputs of the card from now on.
    func open(channels: Int, frames: Int, from fromNetwork: StreamInputs) throws(CardFailure)
    /// After that nothing more comes, except perhaps one last block.
    func close(_ side: CardSide)

    /// Where its clock is. `nil`: the driver does not say so. Only one that says so can be led.
    func clock() -> CardSteering.Point?
    /// From now on it runs so many millionths faster than the clock of this computer. The driver changes to
    /// that gently, and forgets it after ten seconds.
    func lead(_ millionths: Double)

    /// How many blocks have gone through so far. If that stands still, nothing works, whatever the system
    /// says.
    func blocks(_ side: CardSide) -> Int
}

public struct CardFailure: Error, Equatable, Sendable {
    /// Of the system. 0: the card is there, but not the way it should be.
    public var number: Int32

    public init(_ number: Int32 = 0) { self.number = number }
}

public struct CardState: Equatable, Sendable {
    public enum Permission: Equatable, Sendable { case granted, denied, undecided }

    public struct Driver: Equatable, Sendable {
        /// What it says about itself. `nil`: nothing sensible.
        public var name: String?
        public var channels: Int?
        /// It rises whenever the driver changes.
        public var version: Int?

        public init(name: String?, channels: Int?, version: Int? = nil) {
            self.name = name
            self.channels = channels
            self.version = version
        }
    }

    /// It is on this Mac.
    public var isInstalled: Bool
    /// `nil`: the audio system has not loaded it, so there is nothing to open.
    public var driver: Driver?
    public var permission: Permission
    /// How what programs play would come to us if somebody opened `toNetwork` now, or how it comes already.
    public var way: SoundWay
    /// What was opened last is still open, and still the same. If not, but blocks come all the same, that
    /// counts more.
    public var intact: Set<CardSide>
    /// Nobody has to allow anything, or somebody has.
    var mayTakeSound: Bool { way == .shared || permission == .granted }
    /// Those that use the card right now, to play or to record.
    public var programs: [Program]

    public init(
        isInstalled: Bool, driver: Driver?, permission: Permission, way: SoundWay = .microphone(.olderCard),
        intact: Set<CardSide> = [], programs: [Program] = []
    ) {
        self.isInstalled = isInstalled
        self.driver = driver
        self.permission = permission
        self.way = way
        self.intact = intact
        self.programs = programs
    }
}
