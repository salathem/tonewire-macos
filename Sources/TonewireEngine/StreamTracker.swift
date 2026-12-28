// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Finds a chosen stream again if its device sends it to another address now, or in another way.
///
/// **Anybody in the network can announce anything.** So as long as it plays, nothing that is announced
/// changes anything about it, except its name and its origin.
///
/// **Three things say which stream it is:** the number of its session, the address of its origin and its
/// name. If the name and the origin are both new, nobody knows.
///
/// **At another address** it is only followed after five seconds without any packet. If only the name or only
/// the origin is another one, it may also be another device: some give the same number to everything. Then
/// two things must fit besides: this stream has played for a minute, and the other address was first heard of
/// just when this one went away. And the sound must be the same.
///
/// **At the same address** it may have other channels or another format after two seconds in which its
/// packets did not fit. The size of the packets must show that the announcement is right.
struct StreamTracker {
    enum Finding: Equatable {
        /// Only its name or its origin is another one. The sound goes on.
        case rename(IncomingStream)
        /// This is what its device sends now.
        case follow(AnnouncementList.Entry)
    }

    /// What arrives at its address right now.
    struct Arrival {
        /// Packets, whatever is in them.
        var arrives = false
        /// They are as they should be.
        var plays = false
        /// If they are not: how large a frame in them is, and for how long that has been so.
        var bytesPerFrame: Int?
        var wrongFor: Int64 = 0
    }

    static let patience = 5 * FrameTime.second
    /// Packets that do not fit are no accident after so long.
    static let wrongPatience = 2 * FrameTime.second
    /// It must have played for so long before something that is only similar can take its place,
    static let playsFor = 60 * FrameTime.second
    /// and the other one must have been heard of for the first time so soon after its last packet.
    static let window = 300 * FrameTime.second
    /// A new origin at the same address counts after so long. If two devices announce it in turn, it never
    /// does.
    private static let settlesAfter = 60 * FrameTime.second
    private static let limit = 2000

    /// What an announcement says about where.
    private struct Place: Hashable {
        var group: String
        var port: UInt16

        init(_ entry: AnnouncementList.Entry) { (group, port) = (entry.stream.group, entry.stream.port) }
    }

    /// What it knows about one chosen stream.
    private struct Past {
        /// When packets came last, and when it last played. At first, when somebody chose it.
        var lastArrival, lastPlayed: Int64
        /// So long it has played in all, as far as somebody was looking.
        var played: Int64 = 0
        var isPlaying = false
        var lastLook: Int64
        /// At its own address it is announced from somewhere else, since this time.
        var newOrigin: (identity: Announcement.Identity, since: Int64)?
    }

    private var pasts: [Int: Past] = [:]
    /// When something was announced there for the first time, no matter what.
    private var firstHeard: [Place: Int64] = [:]

    /// For tests.
    var known: Int { firstHeard.count }

    /// Everything that is announced right now. Call it before `look`, also if nobody has chosen any stream.
    mutating func note(_ found: [AnnouncementList.Entry]) {
        for entry in found where firstHeard[Place(entry)] == nil { firstHeard[Place(entry)] = entry.heard }
        guard firstHeard.count > Self.limit else { return }
        let places = Set(found.map(Place.init))
        firstHeard = firstHeard.filter { places.contains($0.key) }
    }

    /// - Parameters:
    ///   - found: everything that is announced.
    ///   - isTaken: whether another chosen stream or one of our own is already there.
    mutating func look(
        _ stream: IncomingStream, _ arrival: Arrival, in found: [AnnouncementList.Entry], at now: Int64,
        isTaken: (_ group: UInt32, _ port: UInt16) -> Bool
    ) -> Finding? {
        // Somebody has entered it by hand, so nobody else says anything about it.
        guard let announced = stream.announced else { return nil }
        let here = found.first { entry in
            IPv4.number(entry.stream.group) == stream.group && entry.stream.port == stream.port
        }
        let isStillHere = here.map { Self.isSame($0, stream, announced) } ?? false
        var past = pasts[stream.slot] ?? Past(lastArrival: now, lastPlayed: now, lastLook: now)
        defer { pasts[stream.slot] = past }
        if arrival.arrives { past.lastArrival = now }
        // If nobody has looked for long, nobody knows what was in between.
        if arrival.plays, past.isPlaying { past.played += min(now - past.lastLook, Self.patience) }
        if arrival.plays { past.lastPlayed = now }
        (past.isPlaying, past.lastLook) = (arrival.plays, now)

        if !arrival.plays, let here, isStillHere, Self.fits(here, stream, announced, arrival, past) {
            return .follow(here)
        }
        guard !arrival.arrives, now - past.lastArrival >= Self.patience else {
            let renamed = isStillHere ? here.flatMap { rename(stream, announced, $0, &past, at: now) } : nil
            return renamed.map(Finding.rename)
        }
        // Its device still says that it is here. Then it is only quiet.
        if isStillHere, let here, here.heard > past.lastArrival { return nil }
        let others = found.filter { entry in
            entry != here && entry.heard > past.lastArrival
                && IPv4.number(entry.stream.group).map { !isTaken($0, entry.stream.port) } == true
        }
        let same = others.filter { $0.identity == announced.identity && $0.stream.name == stream.name }
        let possible = announced.identity == nil ? [] : same.isEmpty
            ? others.filter { isSimilar($0, stream, announced, past) } : same
        // At several addresses at once: nobody can know which one is meant.
        return possible.count == 1 ? .follow(possible[0]) : nil
    }

    /// The slot belongs to another stream now.
    mutating func forget(_ slot: Int) { pasts[slot] = nil }

    /// It does not play as we expect it, but its device says at the same address how it is.
    private static func fits(
        _ here: AnnouncementList.Entry, _ stream: IncomingStream, _ announced: IncomingStream.Announced,
        _ arrival: Arrival, _ past: Past
    ) -> Bool {
        if stream.isSameSound(as: here.stream) {
            // Only its packets are marked in another way, or come from elsewhere.
            return here.heard > past.lastPlayed && !announced.isSameMark(as: IncomingStream.Announced(here))
        }
        guard arrival.wrongFor >= wrongPatience, let size = here.stream.format.bytesPerSample else {
            return false
        }
        return arrival.bytesPerFrame == size * here.stream.channels
    }

    /// Only the name or only the origin is another one, and it came just when this stream went away.
    private func isSimilar(
        _ entry: AnnouncementList.Entry, _ stream: IncomingStream, _ announced: IncomingStream.Announced,
        _ past: Past
    ) -> Bool {
        guard entry.identity?.session == announced.identity?.session, past.played >= Self.playsFor,
              entry.identity == announced.identity || entry.stream.name == stream.name,
              stream.isSameSound(as: entry.stream), let first = firstHeard[Place(entry)]
        else { return false }
        return (-Self.patience...Self.window).contains(first - past.lastArrival)
    }

    /// It plays on where it is. `nil`: nothing about it is new.
    private func rename(
        _ stream: IncomingStream, _ announced: IncomingStream.Announced, _ here: AnnouncementList.Entry,
        _ past: inout Past, at now: Int64
    ) -> IncomingStream? {
        var renamed = stream
        renamed.name = here.stream.name
        if let identity = here.identity, identity != announced.identity {
            if past.newOrigin?.identity != identity { past.newOrigin = (identity, now) }
            // Its source stays the old one: that is only for packets that are marked in another way than
            // announced, and with a new one the sound would begin anew.
            if let since = past.newOrigin?.since, now - since >= Self.settlesAfter {
                renamed.announced?.identity = identity
            }
        } else { past.newOrigin = nil }
        return renamed == stream ? nil : renamed
    }

    /// At its own address something else could be announced by now.
    private static func isSame(
        _ here: AnnouncementList.Entry, _ stream: IncomingStream, _ announced: IncomingStream.Announced
    ) -> Bool {
        let hasName = here.stream.name == stream.name
        guard let identity = announced.identity, let theirs = here.identity else {
            return here.source == announced.source || hasName
        }
        return identity.session == theirs.session && (identity.origin == theirs.origin || hasName)
    }
}

extension IncomingStream.Announced {
    /// The receiver recognises the packets by the same things.
    fileprivate func isSameMark(as other: Self) -> Bool {
        payloadType == other.payloadType && source == other.source && isOnlyFormat == other.isOnlyFormat
    }
}
