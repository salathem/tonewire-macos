// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// What an `Engine` can say about itself. Only values, no sentences: how to say it to the user is up to the
/// app.
public struct Report: Equatable, Sendable {
    public var light: Light
    /// `nil`: nobody has set it up yet.
    public var setup: Setup?
    /// At least one stream goes out, be it only with silence.
    public var isSending = false
    /// What programs call the card. That may be another name than the one of the setup. `nil`: it is not
    /// there.
    public var cardName: String?
    /// The programs that play into the card right now, be it only silence.
    public var programs: [Program] = []
    /// In the last two seconds something came that is not silence.
    public var isSounding = false
    /// For devices that do not find the streams by themselves, one text for each stream. Empty: they have not
    /// been announced yet.
    public var descriptions: [String] = []
    /// The driver of the sound card is on this Mac.
    public var hasCard = true

    public init(light: Light, setup: Setup? = nil) {
        self.light = light
        self.setup = setup
    }
}

/// The one thing that somebody has to look at.
public enum Light: Equatable, Sendable {
    /// Everything goes out, in the time of the network clock.
    case green
    /// Everything goes out, but with a clock of our own. Some devices may drift against it.
    case yellow
    /// It does not work, for exactly this reason.
    case orange(Reason)
}

/// Why no sound comes out at the other end. If there are several reasons, the first one that somebody can do
/// something about counts.
public enum Reason: Equatable, Sendable {
    case notSetUp
    /// Something takes a moment. Nobody has to do anything.
    case preparing
    /// It listens for twelve seconds whether somebody else is at this address.
    case checkingAddress

    /// The driver is not on this Mac.
    case cardNotInstalled
    /// The driver is there, but the audio system does not show it.
    case cardNotLoaded
    /// macOS asks the user right now. It calls every sound that a program takes from a card a microphone.
    case microphoneQuestion
    case microphoneDenied
    /// The card is there, but gives no sound. With the number of the system, or 0.
    case cardFails(Int32)
    /// The audio system does not answer any more.
    case audioSystemHangs

    case network(NetworkProblem)
    /// Somebody else sends to our address, and this is theirs.
    case addressTaken(by: UInt32)
    case addressNotAllowed

    /// It goes on by itself in a moment.
    public var isWaiting: Bool { self == .preparing || self == .checkingAddress }
}

/// A program that has the sound card open.
public struct Program: Hashable, Sendable {
    /// The number of its process.
    public var process: Int32
    /// `nil`: it has none.
    public var bundle: String?

    public init(process: Int32, bundle: String? = nil) {
        self.process = process
        self.bundle = bundle
    }
}
