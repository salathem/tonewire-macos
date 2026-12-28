// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio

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

    /// macOS asks the user whether we may take the sound. The answer shows in `look`.
    func askForPermission()

    /// Takes the sound from now on. If it was open, it is closed first.
    func open(channels: Int, into toNetwork: CardToNetwork) throws(CardFailure)
    /// After that nothing more comes, except perhaps one last block.
    func close()

    /// How many blocks have come so far. If that stands still, nothing works, whatever the system says.
    var blocks: Int { get }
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

        public init(name: String?, channels: Int?) {
            self.name = name
            self.channels = channels
        }
    }

    /// It is on this Mac.
    public var isInstalled: Bool
    /// `nil`: the audio system has not loaded it, so there is nothing to open.
    public var driver: Driver?
    public var permission: Permission
    /// What was opened last is still open, and still the same. If not, but blocks come all the same, that
    /// counts more.
    public var isIntact: Bool
    /// Those that play into the card right now.
    public var programs: [Program]

    public init(
        isInstalled: Bool, driver: Driver?, permission: Permission, isIntact: Bool, programs: [Program] = []
    ) {
        self.isInstalled = isInstalled
        self.driver = driver
        self.permission = permission
        self.isIntact = isIntact
        self.programs = programs
    }
}
