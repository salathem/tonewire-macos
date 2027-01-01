// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// What an `Engine` can say about itself. Only values, no sentences: how to say it to the user is up to the
/// app.
public struct Report: Equatable, Sendable {
    /// One of our own streams, in words that other devices understand.
    public struct Description: Equatable, Sendable {
        public var name: String
        /// SDP. Every stream has a text of its own, because no device takes several at once.
        public var text: String

        public init(name: String, text: String) {
            self.name = name
            self.text = text
        }
    }

    /// For what goes into the network. If nothing should, for what comes out of it.
    public var light: Light
    /// `nil`: nobody has set it up yet.
    public var setup: Setup?
    /// At least one stream goes out, be it only with silence.
    public var isSending = false
    /// What programs call the card. That may be another name than the one of the setup. `nil`: it is not
    /// there.
    public var cardName: String?
    /// The programs that use the card right now, to play or to record, be it only silence.
    public var programs: [Program] = []
    /// In the last two seconds something came from them that is not silence.
    public var isSounding = false
    /// For devices that do not find the streams by themselves. Empty: they have not been announced yet.
    public var descriptions: [Description] = []
    /// Of the driver. It rises whenever that changes. `nil`: it is not there.
    public var cardVersion: Int?
    /// How what programs play comes to us. `nil`: the card is not there.
    public var way: SoundWay?
    /// The driver of the sound card is on this Mac.
    public var hasCard = true
    /// It is older than the one that belongs to this app.
    public var isCardOutdated = false
    /// The card runs as fast as the network or another device, not as this computer.
    public var isCardLed = false
    /// In which network this computer is, and whether sound may go out there. `nil`: nobody knows it yet.
    public var place: NetworkWatch.Status?
    /// The cable is in, but nobody has given this computer an address for long.
    public var lacksAddress = false
    /// The network adapter that somebody has chosen is not there. Another one has to be chosen, or this one
    /// plugged in again.
    public var missingAdapter: MissingAdapter?
    /// Everything that somebody has chosen to hear, by its inputs.
    public var incoming: [IncomingReport] = []
    /// How late what goes out is because of this computer, in nanoseconds: from the moment a program plays it
    /// until the packet leaves. The way through the network and the device at the other end come on top.
    /// `nil`: nothing is running.
    public var outgoingDelay: Int64?
    /// When this computer was too busy to send. `nil`: nobody has counted.
    public var gaps: OutgoingGaps?

    public init(light: Light, setup: Setup? = nil) {
        self.light = light
        self.setup = setup
    }
}

/// What went wrong while sending, of all streams together.
public struct OutgoingGaps: Equatable, Sendable {
    /// How often it was more than 5 ms late.
    public var stalls: Int
    /// For how long at most, in nanoseconds.
    public var longestStall: Int64
    /// So many packets were too old and never went out.
    public var leftOut: Int
    /// The system had no room for so many. They never went out either.
    public var refused: Int

    public init(stalls: Int = 0, longestStall: Int64 = 0, leftOut: Int = 0, refused: Int = 0) {
        (self.stalls, self.longestStall) = (stalls, longestStall)
        (self.leftOut, self.refused) = (leftOut, refused)
    }

    /// Nobody has heard them, for whatever reason.
    public var missing: Int { leftOut + refused }
}

/// The one thing that somebody has to look at.
public enum Light: Equatable, Sendable {
    /// Everything works. What goes out is in the time of the network clock.
    case green
    /// Everything goes out, but with a clock of our own. Some devices may drift against it.
    case yellow
    /// It does not work, for exactly this reason.
    case orange(Reason)
    /// Nothing goes out in this network, because somebody wants it that way, and nothing comes in either.
    case off

    var isWorking: Bool { self == .green || self == .yellow }
}

/// Why no sound comes out at the other end. If there are several reasons, the first one that somebody can do
/// something about counts.
public enum Reason: Equatable, Sendable {
    case notSetUp
    /// Something takes a moment. Nobody has to do anything.
    case preparing
    /// It listens for twelve seconds whether somebody else is at this address.
    case checkingAddress
    /// It is not certain yet in which network this computer is. Until then nothing goes out.
    case recognisingNetwork
    /// Nobody has decided yet whether sound may go out in this one.
    case unknownNetwork
    /// The cable is in, but nobody gives this computer an address.
    case noNetworkAddress
    /// It looks at the first packets. Until it is certain what is in them, nobody hears them.
    case checkingStreams
    /// Something should work and does not, so it has begun that anew.
    case reconnecting
    /// The same, but nothing has helped. It goes on trying, but now somebody should look.
    case gaveUp

    /// The driver is not on this Mac.
    case cardNotInstalled
    /// The driver is there, but the audio system does not show it.
    case cardNotLoaded
    /// Something about the card does not work, and it is older than the app.
    case cardOutdated
    /// macOS asks the user right now. It calls every sound that a program takes from a card a microphone.
    case microphoneQuestion
    case microphoneDenied
    /// The card is there, but gives or takes no sound. With the number of the system, or 0.
    case cardFails(Int32)
    /// The audio system does not answer any more.
    case audioSystemHangs

    case network(NetworkProblem)
    /// Somebody else sends to our address, and this is theirs.
    case addressTaken(by: UInt32)
    case addressNotAllowed

    /// It should only listen, but nobody has said to what.
    case nothingChosen
    /// The one with this name does not play.
    case incoming(name: String, IncomingState)

    /// It goes on by itself in a moment.
    public var isWaiting: Bool {
        [.preparing, .checkingAddress, .checkingStreams, .recognisingNetwork, .reconnecting].contains(self)
    }
}

/// A stream from the network, and how it is doing.
public struct IncomingReport: Equatable, Sendable, Identifiable {
    public var stream: IncomingStream
    public var state: IncomingState
    /// It plays, but its packets are not quite what its device has announced.
    public var isUnannounced = false
    /// How late it is because of this computer, in nanoseconds: from the recording at the other end until it
    /// is at the inputs of the card, as if the network had needed no time. `nil`: nothing is running.
    public var delay: Int64?
    /// How much of that was still left at least. 0: it was used up, and there was a dropout. `nil`: nothing
    /// was running yet. This and the two below count since it is connected, or has another delay.
    public var leastReserve: Int64?
    /// Packets that came after their turn, and those that never came.
    public var late = 0
    public var lost = 0

    public var id: Int { stream.slot }

    public init(stream: IncomingStream, state: IncomingState) {
        self.stream = stream
        self.state = state
    }
}

/// The first four are those that every listener must show (SPEC section 5).
public enum IncomingState: Equatable, Sendable {
    /// No packets arrive.
    case missing
    /// Packets arrive, but they are silent.
    case silent
    /// Packets arrive in a format that we cannot play.
    case unreadable
    case playing

    /// It is just beginning, or it was away for a moment.
    case checking
    /// Packets arrive, but with so many channels, not as many as expected.
    case otherChannels(Int)
    /// Packets arrive, but with so many frames per second, not 48 000.
    case otherRate(Int)
    /// Its device now sends something else, with so many channels, and we cannot take that.
    case refused(Incoming.Refusal, channels: Int)
    /// From our side something is in the way.
    case network(NetworkProblem)
    /// The same as the `Reason`.
    case noNetworkAddress
    /// It would play, but the card does not take it.
    indirect case card(Reason)
    /// It plays, but only so many of its channels have room on the card.
    case tooFewInputs(Int)
    /// It is one of those that we send. Nobody wants to hear himself.
    case own

    /// Its sound arrives at the card, at least a part of it.
    /// Something arrives, or is announced, and it does not work. It goes on by itself if that changes.
    public var isImpossible: Bool {
        switch self {
        case .unreadable, .otherChannels, .otherRate, .refused: true
        default: false
        }
    }
    public var isFine: Bool { [.playing, .silent].contains(self) }
    /// At least a part of it can be heard.
    public var isPlaying: Bool {
        if case .tooFewInputs(let count) = self { count > 0 } else { self == .playing }
    }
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
