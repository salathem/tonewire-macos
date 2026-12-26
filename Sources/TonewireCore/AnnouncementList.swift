// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// All streams that are being announced at the moment.
public struct AnnouncementList: Sendable {
    /// Talkers usually repeat themselves about every ten seconds.
    public static let forgetsAfter = 60 * FrameTime.second
    /// No more are kept, even if someone floods the network.
    private static let limit = 256

    private var heard: [UInt64: (last: Int64, streams: [Announcement.Stream])] = [:]

    public init() {}

    public mutating func take(_ new: Announcement, at time: Int64) {
        if new.isDeletion {
            heard[new.id] = nil
        } else if heard[new.id] != nil || heard.count < Self.limit {
            heard[new.id] = (time, new.streams)
        }
    }

    /// Sorted by name, every address once. Never more than 256 either, because a window
    /// shows each one as a line.
    public mutating func list(at now: Int64) -> [Announcement.Stream] {
        heard = heard.filter { now - $0.value.last < Self.forgetsAfter }
        // Two for the same address: the newer one is more likely to be right.
        let newestFirst = heard.sorted { ($1.value.last, $0.key) < ($0.value.last, $1.key) }
        var known: Set<String> = []
        let streams = newestFirst.flatMap(\.value.streams).filter {
            known.insert("\($0.group):\($0.port)").inserted
        }
        let sorted = streams.sorted { ($0.name, $0.group, $0.port) < ($1.name, $1.group, $1.port) }
        return Array(sorted.prefix(Self.limit))
    }
}
