// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What a listener can say about one stream (SPEC section 5).
public enum StreamState: Equatable, Sendable {
    /// Nothing has come yet, or it is still being checked. That takes about one second.
    case searching
    case playing
    /// Packets arrive, but for two seconds there was no sound in them.
    case silent
    /// It was there, but nothing has come for one second, or it is being checked again.
    case gone
    /// It sends this many channels, not as many as expected.
    case otherChannels(Int)
    /// It sends this many frames per second, not 48 000.
    case otherRate(Int)
    /// Its packets have this payload type, but another one was announced, and not everything is given
    /// that would allow us to play it all the same.
    case otherPayloadType(UInt8)
    /// Packets arrive in a format we cannot play.
    case unreadable
}

public struct StreamStatus: Equatable, Sendable {
    public var state = StreamState.searching
    /// Packets that never came.
    public var lost = 0
    /// Packets that came after their turn.
    public var late = 0
    /// Its timestamps do not match those of the other streams.
    public var hasOwnTime = false
    /// It plays, but its packets have this payload type, and another one was announced. Tell the user
    /// (SPEC section 2).
    public var unannouncedPayloadType: UInt8?
    /// So often it drifted away from the other streams on its timeline and had to begin anew. Then it has another
    /// clock, whatever it says, and belongs on a timeline of its own.
    public var drifts = 0
    /// Packets arrive but are not played, at least not yet: so many bytes a frame in them has, all channels
    /// together. That shows whether an announcement fits them. `nil`: it plays, or nothing regular arrives.
    public var bytesPerFrame: Int?

    public init(
        state: StreamState = .searching, lost: Int = 0, late: Int = 0, hasOwnTime: Bool = false,
        unannouncedPayloadType: UInt8? = nil, drifts: Int = 0, bytesPerFrame: Int? = nil
    ) {
        self.state = state
        self.lost = lost
        self.late = late
        self.hasOwnTime = hasOwnTime
        self.unannouncedPayloadType = unannouncedPayloadType
        self.drifts = drifts
        self.bytesPerFrame = bytesPerFrame
    }
}
