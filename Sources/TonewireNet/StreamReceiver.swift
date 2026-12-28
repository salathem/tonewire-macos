// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireCore

/// A stream that a `StreamReceiver` should get.
public struct WantedStream: Equatable, Sendable {
    /// 0 to 7. If there is no such slot, nothing happens.
    public var slot: Int
    /// Any multicast address, for example `239.69.10.1`.
    public var group: String
    public var port: UInt16
    /// From an announcement, or entered by hand.
    public var expected: ExpectedStream
    /// 0 to 7. Streams from the same device, or with the same network clock, belong on the same one: then they stay
    /// together to the frame. The others should have one of their own. Otherwise one that is late holds up all of
    /// them, and whoever has another clock has to begin anew now and then. See `Receiver`.
    public var timeline: Int

    public init(slot: Int, group: String, port: UInt16, expected: ExpectedStream, timeline: Int = 0) {
        self.slot = slot
        self.group = group
        self.port = port
        self.expected = expected
        self.timeline = timeline
    }

    /// One that a `StreamFinder` has found. `nil`: we cannot play that.
    public init?(slot: Int, _ found: AnnouncementList.Entry) {
        guard let expected = ExpectedStream(found.stream, announcedBy: found.source) else { return nil }
        self.init(slot: slot, group: found.stream.group, port: found.stream.port, expected: expected)
    }
}

/// Listens to up to eight streams on one network interface, and gives their sound to a `BlockSink`.
/// It never sends anything.
///
/// It only knows the streams it was given. An announcement that ends or is withdrawn changes nothing here:
/// anybody could forge that (SPEC section 4).
public final class StreamReceiver: Sendable {
    private struct Content {
        var streams: [WantedStream]
        /// By timeline. Those that are missing are as usual.
        var timings: [Receiver.Timing] = []
        var reception: Reception?
        /// The one before, as long as it still runs.
        weak var previous: Reception?
    }

    private let content: Mutex<Content>
    private let create: @Sendable ([WantedStream]) -> Reception

    /// `interface` is the name the system uses, for example `en7`. Only there it joins the groups
    /// (SPEC section 5).
    public convenience init(interface: String, streams: [WantedStream] = [], sink: any BlockSink) {
        self.init(streams: streams) { Reception(interface: interface, streams: $0, sink: sink) }
    }

    /// For tests: they pretend that there is no cable, or that a socket breaks.
    init(streams: [WantedStream], create: @escaping @Sendable ([WantedStream]) -> Reception) {
        content = Mutex(Content(streams: streams))
        self.create = create
    }

    deinit { stop() }

    /// Returns at once. If something does not work, the status says so, and it keeps trying by itself. Only if
    /// the system has no thread left, somebody must stop and start it again.
    public func start() {
        content.withLock { content in
            guard content.reception == nil else { return }
            let new = create(content.streams)
            content.reception = new
            new.set(content.timings)
            new.start(after: content.previous)
        }
    }

    /// Returns at once. The sink may still be called for a moment.
    public func stop() {
        content.withLock { content in
            guard let reception = content.reception else { return }
            reception.stop()
            content.previous = reception
            content.reception = nil
        }
    }

    /// Other streams from now on. Those that stay the same are not interrupted.
    public func want(_ streams: [WantedStream]) {
        content.withLock { content in
            content.streams = streams
            content.reception?.want(streams)
        }
    }

    /// By timeline: how long the streams on it wait for each other. That interrupts nobody.
    public func set(_ timings: [Receiver.Timing]) {
        content.withLock { content in
            content.timings = timings
            content.reception?.set(timings)
        }
    }

    /// By slot. Empty as long as it does not run. The peaks start again after that.
    public var status: [Int: ReceptionStatus] { reception?.status ?? [:] }

    /// How long it takes from the recording of a frame until the sink gets it, in nanoseconds: the longest
    /// time of the last one to two seconds, of all streams together.
    /// `nil`: nothing is playing.
    ///
    /// The time the fastest packets were underway is not in it. Without a network clock nobody can measure
    /// that. What the sink keeps in reserve comes on top (SPEC section 6).
    public var delay: Int64? { reception?.delay }

    /// For tests.
    var reception: Reception? { content.withLock { $0.reception } }
}

/// What a `StreamReceiver` can say about a stream.
public struct ReceptionStatus: Equatable, Sendable {
    /// Why it cannot arrive at all. `nil`: from our side everything is fine.
    public var problem: NetworkProblem?
    public var stream: StreamStatus
    /// The highest level since the last time somebody asked, from 0 to 1.
    public var peak: Float
    /// How often it was away for a second or longer and came back. What was missing then is not in
    /// `stream.lost`.
    public var outages: Int
    /// How long the last one took, in nanoseconds.
    public var lastOutage: Int64
    /// The address that its packets come from. `nil`: none has come yet.
    public var source: UInt32?

    public init(
        problem: NetworkProblem? = nil, stream: StreamStatus = StreamStatus(), peak: Float = 0,
        outages: Int = 0, lastOutage: Int64 = 0, source: UInt32? = nil
    ) {
        self.problem = problem
        self.stream = stream
        self.peak = peak
        self.outages = outages
        self.lastOutage = lastOutage
        self.source = source
    }
}
