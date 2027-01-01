// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore
import TonewireNet

/// Turns what the engine sees into lines for the `Diary`: only what is different from the last time. It only
/// calculates.
struct Chronicle {
    /// Everything that is worth a line.
    struct Sight: Equatable {
        var interface: String?
        /// `nil`: nobody has looked yet.
        var asksFirst: Bool?
        var address: UInt32?
        var place: NetworkWatch.Status?
        var clock = NetworkClock.Status.searching
        var light = Light.orange(.notSetUp)
        var isSending = false
        var cannotAnnounce = false
        /// By slot, with the address.
        var incoming: [Int: (address: String, state: IncomingState)] = [:]
        var hasCard = false
        /// So often sound was missing between the card and the network.
        var dropouts = 0
        /// How the sound of programs comes to us, and how long it takes until it leaves. `nil`: nothing goes
        /// out.
        var way: SoundWay?
        var delay: Int64?

        static func == (one: Self, other: Self) -> Bool {
            one.interface == other.interface && one.asksFirst == other.asksFirst && one.address == other.address && one.place == other.place
                && one.clock == other.clock && one.light == other.light && one.isSending == other.isSending
                && one.cannotAnnounce == other.cannotAnnounce && one.hasCard == other.hasCard
                && one.dropouts == other.dropouts && one.way == other.way
                && one.incoming.count == other.incoming.count
                && one.incoming.allSatisfy { slot, it in
                    other.incoming[slot].map { $0.address == it.address && $0.state == it.state } == true
                }
        }
    }

    private var last: Sight?
    /// Every clock gets a number: its name would be the hardware address of a device.
    private var clocks: [PTPClock] = []
    /// The last way of the sound, since when, and whether its delay was written down.
    private var way: (is: SoundWay, since: Int64, isMeasured: Bool)?
    /// Dropouts since this minute began.
    private var minute: (begin: Int64, dropouts: Int)?

    /// `now`: on the `HostClock`.
    mutating func note(_ new: Sight, at now: Int64) -> [String] {
        var lines: [String] = []
        let old = last ?? Sight()
        defer { last = new }
        if new.interface != old.interface {
            lines.append(new.interface.map { "Interface: \($0)" } ?? "No interface is set up")
        }
        if let asks = new.asksFirst, asks != old.asksFirst {
            lines.append(asks ? "Asks before it sends in a new network" : "Sends in every network at once")
        }
        if let place = place(new, old) { lines.append(place) }
        if new.address != old.address {
            lines.append(new.address.map { "Address: \(IPv4.text($0))" } ?? "Address: none")
        }
        if new.clock != old.clock { lines.append("Network clock: " + name(new.clock)) }
        if new.hasCard != old.hasCard { lines.append(new.hasCard ? "Sound card: there" : "Sound card: gone") }
        if new.isSending != old.isSending || new.light != old.light {
            lines.append("Sending: \(new.isSending ? "on" : "off"), \(Self.reason(new.light))")
        }
        if new.cannotAnnounce != old.cannotAnnounce {
            lines.append(new.cannotAnnounce ? "Announcements do not go out" : "Announcements go out again")
        }
        for slot in Set(new.incoming.keys).union(old.incoming.keys).sorted() {
            let (one, before) = (new.incoming[slot], old.incoming[slot])
            guard one?.state != before?.state || one?.address != before?.address else { continue }
            let address = one?.address ?? before?.address ?? ""
            lines.append("Receiving \(slot + 1) (\(address)): \(one.map { Self.word($0.state) } ?? "removed")")
        }
        lines += sound(new, at: now)
        if let missing = dropouts(new, at: now) { lines.append(missing) }
        return lines
    }

    /// The number only says something once it has run for a while.
    private static let settles = 10 * FrameTime.second

    private mutating func sound(_ new: Sight, at now: Int64) -> [String] {
        guard let current = new.way else { return [] }
        guard let last = way, last.is == current else {
            way = (current, now, false)
            return ["Sound from programs: \(Self.word(current))"]
        }
        guard !last.isMeasured, now - last.since >= Self.settles, let delay = new.delay else { return [] }
        way?.isMeasured = true
        let tenths = Int((Double(delay) / 100_000).rounded())
        let time = "\(tenths / 10).\(tenths % 10) ms until it leaves"
        return ["Sound from programs: \(time), \(new.dropouts) dropouts"]
    }

    static func word(_ way: SoundWay) -> String {
        switch way {
        case .shared: "without the microphone"
        case .microphone(.chosen): "through the microphone, because somebody has chosen that here"
        case .microphone(.olderCard): "through the microphone, because the sound card is an older version"
        case .microphone(.refused(let why)): "through the microphone, because \(why)"
        case .microphone(.failed(let number)):
            "through the microphone, because the shared memory does not open (\(number))"
        case .microphone(.lifeless): "through the microphone, because nothing comes into the shared memory"
        }
    }

    private func place(_ new: Sight, _ old: Sight) -> String? {
        guard new.place != old.place else { return nil }
        func network(_ status: NetworkWatch.Status?) -> KnownNetwork? {
            switch status {
            case .asking(let one), .allowed(let one), .refused(let one): one
            case nil, .nowhere, .recognising: nil
            }
        }
        let (here, before) = (network(new.place), network(old.place))
        guard let here else {
            return switch new.place {
            case .nowhere(let problem): "Network: none, \(Self.word(problem))"
            case .recognising: "Network: looking which one it is"
            default: nil
            }
        }
        // Only when it was seen last has changed.
        guard here.id != before?.id || here.sends != before?.sends else { return nil }
        let answer = here.sends.map { $0 ? "may send here" : "must not send here" } ?? "nobody has answered"
        let kind = here.hasRouter ? "with a router" : "without a router"
        // Nobody can read anything about the router in it.
        let name = "\(here.id.prefix(4)) (\(here.range), \(kind))"
        return here.id == before?.id ? "Answer for network \(name): \(answer)" : "Network: \(name), \(answer)"
    }

    private mutating func name(_ status: NetworkClock.Status) -> String {
        func number(_ clock: PTPClock) -> Int {
            if let place = clocks.firstIndex(of: clock) { return place + 1 }
            if clocks.count >= 100 { clocks = [] }
            clocks.append(clock)
            return clocks.count
        }
        return switch status {
        case .searching: "none"
        case .following(let clock): "follows number \(number(clock))"
        case .lost(let clock): "number \(number(clock)) has stopped"
        case .problem(.portTaken): "blocked, another program has its ports"
        case .problem(let problem): "does not work, \(Self.word(problem))"
        }
    }

    private mutating func dropouts(_ new: Sight, at now: Int64) -> String? {
        guard let begin = minute, new.dropouts >= begin.dropouts else {
            minute = (now, new.dropouts)
            return nil
        }
        guard now - begin.begin >= 60 * FrameTime.second else { return nil }
        minute = (now, new.dropouts)
        let count = new.dropouts - begin.dropouts
        return count > 0 ? "The sound card had no sound ready \(count) times in the last minute" : nil
    }

    static func reason(_ light: Light) -> String {
        switch light {
        case .green: "in the time of the network"
        case .yellow: "with a clock of our own"
        case .off: "somebody wants it off here"
        // The name of a stream may be the name of a person.
        case .orange(.incoming(_, let state)): "a stream does not play: \(word(state))"
        case .orange(.addressTaken): "another device has the address"
        case .orange(.network(let problem)): word(problem)
        case .orange(let reason): "\(reason)"
        }
    }

    static func word(_ state: IncomingState) -> String {
        if case .network(let problem) = state { return word(problem) }
        return "\(state)"
    }

    static func word(_ problem: NetworkProblem) -> String {
        switch problem {
        case .noInterface: "no interface"
        case .noAddress: "no cable or no address"
        case .wiFi: "this is Wi-Fi"
        case .unusableTarget: "an address that does not work"
        case .portTaken: "another program has the port"
        case .notPermitted(let number): "macOS does not permit it (\(number))"
        case .system(let number): "error \(number)"
        }
    }
}
