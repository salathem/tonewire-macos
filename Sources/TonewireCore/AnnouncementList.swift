// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// All streams that are being announced, or were until recently (SPEC section 4).
///
/// Only a list. A stream that is playing goes on, no matter what happens here.
public struct AnnouncementList: Sendable {
    public struct Entry: Equatable, Sendable {
        public let stream: Announcement.Stream
        /// The address its announcement names as the source.
        public let source: UInt32
        /// `false`: show it as "not seen recently". It may well be there: some talkers repeat
        /// themselves only every few minutes.
        public let seenRecently: Bool
        /// Which stream it is, also after everything else has changed. `nil`: its announcement does not say.
        public let identity: Announcement.Identity?
        /// When it was announced last, in the time that `take` was given. It does not make two entries
        /// different: otherwise the list would be a new one with every repetition.
        public let heard: Int64

        public static func == (one: Entry, other: Entry) -> Bool {
            one.stream == other.stream && one.source == other.source && one.seenRecently == other.seenRecently
                && one.identity == other.identity
        }

        public init(
            stream: Announcement.Stream, source: UInt32, seenRecently: Bool,
            identity: Announcement.Identity? = nil, heard: Int64 = 0
        ) {
            self.stream = stream
            self.source = source
            self.seenRecently = seenRecently
            self.identity = identity
            self.heard = heard
        }
    }

    /// Talkers usually repeat themselves about every ten seconds.
    public static let recentFor = 60 * FrameTime.second
    /// Nothing is removed earlier, unless its talker withdraws it or the list is full.
    public static let keptFor = 3600 * FrameTime.second
    /// No more are kept, even if someone floods the network.
    private static let limit = 256

    private struct Heard {
        let source: UInt32
        let identity: Announcement.Identity?
        var last: Int64
        var streams: [Announcement.Stream]
        /// The last few gaps between two announcements. The longest one counts: an announcement that
        /// arrives twice must not make it look shorter. Few, so that an outage is soon forgotten.
        var gaps: [Int64] = []

        func isRecent(at now: Int64) -> Bool { now - last < AnnouncementList.recentFor }
        func isExpired(at now: Int64) -> Bool {
            now - last >= max(AnnouncementList.keptFor, 10 * (gaps.max() ?? 0))
        }
    }

    private var heard: [UInt64: Heard] = [:]

    public init() {}

    public mutating func take(_ new: Announcement, at time: Int64) {
        guard !new.isDeletion else { return remove(new.id, at: time) }
        if let known = heard[new.id], !known.isExpired(at: time) {
            let gaps = (known.gaps + [time - known.last]).suffix(4)
            heard[new.id] = Heard(
                source: new.source, identity: new.identity, last: time, streams: new.streams,
                gaps: Array(gaps))
        } else if heard[new.id] != nil || makeRoom(at: time) {
            heard[new.id] = Heard(
                source: new.source, identity: new.identity, last: time, streams: new.streams)
        }
    }

    private mutating func remove(_ id: UInt64, at time: Int64) {
        guard let gone = heard.removeValue(forKey: id) else { return }
        // An older description of the same stream may still be here, hidden behind the newer one.
        // It must not come back now.
        let addresses = Set(gone.streams.map(\.address))
        heard = heard.compactMapValues { other in
            guard !other.isRecent(at: time) else { return other }
            var rest = other
            rest.streams.removeAll { addresses.contains($0.address) }
            return rest.streams.isEmpty ? nil : rest
        }
    }

    /// `false`: the list is full, and everything in it was seen recently. Otherwise whoever floods
    /// the network could push out what is really there.
    private mutating func makeRoom(at now: Int64) -> Bool {
        guard heard.count >= Self.limit else { return true }
        heard = heard.filter { !$0.value.isExpired(at: now) }
        guard heard.count >= Self.limit,
              let oldest = heard.min(by: { ($0.value.last, $0.key) < ($1.value.last, $1.key) })
        else { return true }
        guard !oldest.value.isRecent(at: now) else { return false }
        heard[oldest.key] = nil
        return true
    }

    /// Sorted by name, every address once. Never more than 256 either, because a window
    /// shows each one as a line.
    public mutating func list(at now: Int64) -> [Entry] {
        heard = heard.filter { !$0.value.isExpired(at: now) }
        // Two for the same address: the newer one is more likely to be right.
        let newestFirst = heard.sorted { ($1.value.last, $0.key) < ($0.value.last, $1.key) }
        var known: Set<String> = []
        var recent: [Entry] = []
        var older: [Entry] = []
        for (_, heard) in newestFirst {
            let isRecent = heard.isRecent(at: now)
            for stream in heard.streams where known.insert(stream.address).inserted {
                let entry = Entry(
                    stream: stream, source: heard.source, seenRecently: isRecent, identity: heard.identity,
                    heard: heard.last)
                if isRecent { recent.append(entry) } else { older.append(entry) }
            }
        }
        // If there are too many, those that were seen recently stay.
        let first = Self.sorted(recent).prefix(Self.limit)
        return Self.sorted(first + Self.sorted(older).prefix(Self.limit - first.count))
    }

    private static func sorted(_ entries: some Sequence<Entry>) -> [Entry] {
        entries.sorted {
            let (a, b) = ($0.stream, $1.stream)
            return (a.name, a.group, a.port) < (b.name, b.group, b.port)
        }
    }
}
