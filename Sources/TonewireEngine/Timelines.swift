// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// Decides which streams lie on the same timeline of the receiver.
///
/// On the same one they stay together to the frame, like the 16 channels of a device that sends two streams.
/// For that they need the same clock: they come from the same device, or their devices follow the same
/// network clock. All others have a timeline of their own. So none of them ever waits for another one, and it
/// does not matter how fast the clock of each device runs.
struct Timelines {
    /// What the streams of one timeline have in common.
    enum Key: Hashable {
        case clock(String)
        /// By its address.
        case device(UInt32)
        /// Only the stream in this slot.
        case alone(Int)
    }

    private struct Place {
        var stream: WantedStream
        var key: Key
        var timeline: Int
    }

    private var places: [Int: Place] = [:]
    /// Whatever these say: they had another clock than the others.
    private var strays: Set<Int> = []

    /// By slot.
    var timelines: [Int: Int] { places.mapValues(\.timeline) }

    /// - Parameters:
    ///   - streams: all that somebody wants, with their announcements.
    ///   - statuses: what is known about each of them so far, by slot.
    mutating func arrange(_ streams: [IncomingStream], _ statuses: [Int: ReceptionReport]) {
        let wanted = streams.compactMap { stream in stream.wanted.map { (stream, $0) } }
        // Whoever has gone makes room first.
        places = places.filter { slot, place in wanted.contains { $0.1 == place.stream && $0.1.slot == slot }
        }
        strays.formIntersection(places.keys)
        for (stream, wish) in wanted {
            let status = statuses[stream.slot] ?? ReceptionReport()
            if places[stream.slot] != nil, status.hasDrifted { strays.insert(stream.slot) }
            // As long as it plays, it stays where it is. Moving it would interrupt it.
            if places[stream.slot] != nil, status.plays { continue }
            let key = key(of: stream, status)
            guard places[stream.slot]?.key != key else { continue }
            places[stream.slot] = nil
            guard let timeline = timeline(for: key) else { continue }
            places[stream.slot] = Place(stream: wish, key: key, timeline: timeline)
        }
    }

    private func key(of stream: IncomingStream, _ status: ReceptionReport) -> Key {
        if strays.contains(stream.slot) { return .alone(stream.slot) }
        if let clock = stream.announced?.clock { return .clock(clock) }
        // Nobody has announced it, so its packets say where they come from. It is still silent then.
        return (stream.announced?.source ?? status.source).map(Key.device) ?? .alone(stream.slot)
    }

    /// There are as many as slots, so there always is one.
    private func timeline(for key: Key) -> Int? {
        if let same = places.values.first(where: { $0.key == key }) { return same.timeline }
        let used = Set(places.values.map(\.timeline))
        return (0..<Receiver.slots).first { !used.contains($0) }
    }
}

/// What `Timelines` has to know about a stream.
struct ReceptionReport {
    var plays = false
    /// More than once. A single time may also have been a jam that only this stream was in.
    var hasDrifted = false
    /// Where its packets come from.
    var source: UInt32?
}
