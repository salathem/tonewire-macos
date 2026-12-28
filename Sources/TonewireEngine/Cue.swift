// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio

/// Lets somebody hear a single channel for a moment, to find out what it is and whether it sounds right. Only
/// as long as he presses.
public protocol Cue: AnyObject, Sendable {
    /// From now on this channel is heard, and no other one. Without a chosen device nothing happens.
    func press(_ source: CueSource, _ channel: NetworkChannel)
    /// Silent, with a short fade.
    func release()
    /// Somebody still presses. If that is not said at least five times per second, it falls silent by itself.
    func keepAlive()

    /// Everything that one can listen with. Our own card is not among them.
    var devices: [SoundDevice] { get }
    /// `nil`: none. It never chooses one by itself, and never takes another one instead.
    var chosen: String? { get }
    /// Another one is as quiet as at first: nobody knows how loud it is.
    func choose(_ id: String?)
    /// In decibels, see `CueVolume`.
    var volume: Double { get set }
    var status: CueStatus { get }
}

public enum CueSource: Hashable, Sendable {
    /// What goes out into the network.
    case sent
    /// What comes from there.
    case received
}

public struct SoundDevice: Equatable, Sendable, Identifiable {
    /// It stays the same if the device is unplugged and comes back.
    public var id: String
    public var name: String

    public init(id: String, name: String) { (self.id, self.name) = (id, name) }
}

public enum CueStatus: Equatable, Sendable {
    case noDevice
    /// A device is chosen, and nobody presses.
    case silent
    /// Somebody presses, and nothing is heard yet.
    case waiting
    case playing
    /// The device is not there.
    case missing
    /// Another program has it for itself alone.
    case taken
    /// It does not open, with the number of Core Audio.
    case failed(Int32)
}

/// How loud one can listen, in decibels below full level.
public enum CueVolume {
    public static let range = -60.0...0
    public static let usual = -20.0
}
