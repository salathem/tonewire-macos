// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireEngine

/// Everything that one half of the window shows, except the levels. For sending and receiving the same.
struct FieldContent: Equatable {
    enum Lamp: Equatable {
        /// It runs, also if nothing plays, or if it follows a clock of its own.
        case green
        /// It starts or looks for something. Nobody has to do anything.
        case yellow
        /// Somebody has to do something.
        case orange
        case off
    }

    /// A stream, above its channels. Or the place for the next one.
    struct Bar: Equatable, Identifiable {
        enum Kind: Hashable {
            /// One of our own, by its place.
            case own(Int)
            /// One from the network, by its slot.
            case incoming(Int)
            case add
            /// Nothing goes out, and here somebody can change that.
            case turnOn
            /// The same, only for this network.
            case allowHere

            /// Not a stream, but something to click.
            var isOffer: Bool { [.add, .turnOn, .allowHere].contains(self) }
        }
        enum Health: Equatable {
            /// It arrives. Also if it is silent: only the details say so.
            case fine
            case waiting
            case problem
            /// It does nothing until somebody has decided.
            case off
        }

        var kind: Kind
        var name = ""
        /// The first channel is 1.
        var channels: ClosedRange<Int>
        var health = Health.fine
        var id: Kind { kind }
    }

    /// Numbers that belong together, and whether somebody should look at them.
    struct Count: Equatable {
        var text: String
        var isNew = false
    }

    var side: Side
    var title: String
    var lamp: Lamp
    /// Of the card.
    var channels: Int
    var delay: String
    var counts: [Count]
    /// Stands in place of `counts`. The whole of it is in the details.
    var reason: String?
    var bars: [Bar] = []
    /// Nothing here is used.
    var isOff = false
    /// This stands in place of both lines: a question, and below it two buttons.
    var question: String?

    /// The channels in rows, as they stand in the window. The first one is 1.
    var rows: [ClosedRange<Int>] {
        stride(from: 1, through: channels, by: Look.places(channels)).map {
            $0...min($0 + Look.places(channels) - 1, channels)
        }
    }

    /// Who lies on this channel. `nil`: nobody.
    func bar(on channel: Int) -> Bar? { bars.first { !$0.kind.isOffer && $0.channels.contains(channel) } }
}

// MARK: - What a report means

extension FieldContent {
    /// `seen`: up to these numbers somebody has already looked.
    static func sending(_ report: Report, seen: Seen, hasEverPlayed: Bool) -> FieldContent {
        let setup = report.setup
        var field = FieldContent(
            side: .sending, title: Words.delaySending.text, lamp: .off, channels: setup?.channels ?? 2,
            delay: Words.delayIs.with(milliseconds(report.outgoingDelay)),
            counts: [
                Count(
                    text: Words.stalled.with(number(report.gaps?.stalls)),
                    isNew: report.gaps?.stalls ?? 0 > seen.stalls),
                Count(
                    text: Words.leftOut.with(number(report.gaps?.missing)),
                    isNew: report.gaps?.missing ?? 0 > seen.leftOut),
            ])
        guard let setup, setup.sends else {
            (field.isOff, field.reason) = (true, Words.sendingIsOff.text)
            field.bars = [Bar(kind: .turnOn, channels: 1...min(field.channels, Look.places(field.channels)))]
            return field
        }
        if case .refused = report.place {
            (field.isOff, field.reason) = (true, Words.refusedHere.text)
            field.bars = [
                Bar(kind: .allowHere, channels: 1...min(field.channels, Look.places(field.channels)))
            ]
            return field
        }
        field.lamp = Lamp(report.light)
        if report.light == .orange(.unknownNetwork) { field.question = Words.askTitle.text }
        if case .orange = report.light { field.reason = Explanation(report).title } else if !hasEverPlayed {
            // The first thing that somebody has to do after the setup.
            field.reason = Words.chooseOutput.with(report.cardName ?? setup.name)
        }
        let health: Bar.Health = switch field.lamp {
        case .yellow: .waiting
        case .orange: field.question == nil ? .problem : .off
        default: .fine
        }
        field.bars = (0..<setup.streamCount).map { place in
            let first = place * Setup.channelsPerStream + 1
            return Bar(
                kind: .own(place), name: setup.streamName(place),
                channels: first...min(first + Setup.channelsPerStream - 1, setup.channels), health: health)
        }
        return field
    }

    static func receiving(
        _ report: Report, _ incoming: Incoming, seen: Seen, isUnreadable: Bool
    ) -> FieldContent {
        let (setup, streams) = (report.setup, report.incoming)
        let channels = setup?.channels ?? 2
        // One that is off says nothing about the others.
        let playing = streams.filter { $0.delay != nil }
        let shown = playing.filter { $0.stream.delay == nil }.first ?? playing.first
        var delay = Words.delayIs.with(
            milliseconds(shown?.delay ?? setup.map { Int64($0.receiveDelay) * 1_000_000 }))
        if let least = playing.compactMap(\.leastReserve).min() {
            delay += " · " + Words.reserveIs.with(milliseconds(least))
        }
        let isNew = { (count: (IncomingReport) -> Int, seen: [Int: Int]) in
            streams.contains { count($0) > seen[$0.stream.slot] ?? 0 }
        }
        var field = FieldContent(
            side: .receiving, title: Words.delayReceiving.text, lamp: streams.isEmpty ? .off : .green,
            channels: channels, delay: delay,
            counts: [
                Count(
                    text: Words.tooLate.with(streams.map(\.late).reduce(0, +)),
                    isNew: isNew(\.late, seen.late)),
                Count(
                    text: Words.lost.with(streams.map(\.lost).reduce(0, +)), isNew: isNew(\.lost, seen.lost)),
            ])
        field.bars = streams.compactMap { one in
            guard one.stream.firstInput <= channels else { return nil }
            return Bar(
                kind: .incoming(one.stream.slot), name: one.stream.name,
                channels: one.stream.firstInput...min(one.stream.inputs.upperBound, channels),
                health: one.state.health)
        }
        if let one = streams.first(where: { $0.state.health == .problem }) {
            field.lamp = .orange
            field.reason = "\(one.stream.name): \(Explanation.sentence(one, setup) ?? "")"
        } else if isUnreadable {
            (field.lamp, field.reason) = (.orange, Words.incomingLost.text)
        } else if streams.contains(where: { $0.state.health == .waiting }) { field.lamp = .yellow }
        if let free = freePlaces(incoming, channels) { field.bars.append(Bar(kind: .add, channels: free)) }
        field.bars.sort { $0.channels.lowerBound < $1.channels.lowerBound }
        return field
    }

    /// The first free inputs next to each other, up to the end of their row. `nil`: there are none, or nobody
    /// could take another stream.
    static func freePlaces(_ incoming: Incoming, _ channels: Int) -> ClosedRange<Int>? {
        guard incoming.streams.count < Incoming.limit else { return nil }
        let isFree = { (input: Int) in !incoming.streams.contains { $0.inputs.contains(input) } }
        guard let first = (1...channels).first(where: isFree) else { return nil }
        let places = Look.places(channels)
        let end = min((first - 1) / places * places + places, channels)
        return first...((first...end).first { !isFree($0) }.map { $0 - 1 } ?? end)
    }

    /// From nanoseconds. A number that is whole needs no zero after the point.
    static func milliseconds(_ time: Int64?) -> String {
        time.map { (Double($0) / 1e6).formatted(.number.precision(.fractionLength(0...1))) } ?? "–"
    }

    private static func number(_ count: Int?) -> String { count.map { "\($0)" } ?? "–" }
}

extension FieldContent.Lamp {
    /// What the engine calls yellow is only a clock of its own.
    init(_ light: Light) {
        self = switch light {
        case .green, .yellow: .green
        case .orange(let reason): reason.isWaiting ? .yellow : .orange
        case .off: .off
        }
    }
}

/// How high these numbers were when somebody last looked at them. By slot for what comes in.
struct Seen: Equatable {
    var stalls = 0, leftOut = 0
    var late: [Int: Int] = [:], lost: [Int: Int] = [:]
}

extension IncomingState {
    var health: FieldContent.Bar.Health {
        switch self {
        case .playing, .silent: .fine
        case .checking: .waiting
        default: .problem
        }
    }
}
