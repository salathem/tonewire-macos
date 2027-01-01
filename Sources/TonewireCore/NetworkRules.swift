// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What the system says about one interface at one moment.
public struct NetworkSighting: Equatable, Sendable {
    public enum Router: Equatable, Sendable {
        /// The system knows of none.
        case none
        /// There should be one, but it has not answered yet.
        case expected
        /// It has answered: its hardware address and its own one.
        case known(hardware: String, address: String)
        /// The system does not say so, but somebody on this computer has heard from it, so long ago. It may
        /// have been in another network. So it only counts if that was after the cable went in.
        case heard(hardware: String, address: String, age: Int64)
    }

    /// There is a cable in it, and somebody at the other end.
    public var isLinked: Bool
    /// Ours, from which we send. `nil`: there is none yet.
    public var address: UInt32?
    public var mask: UInt32
    public var router: Router

    public init(isLinked: Bool, address: UInt32?, mask: UInt32 = 0, router: Router = .none) {
        self.isLinked = isLinked
        self.address = address
        self.mask = mask
        self.router = router
    }
}

/// Decides in which network we are, and what may go out there. It only calculates, so every rule can be tried
/// without a cable.
///
/// **Every connection has a number.** As long as it stays the same, only a person changes what is allowed.
/// Then everything may still fade out and say goodbye. With another number the network itself is another one:
/// what belongs to the old one must stop at once and say nothing more.
package struct NetworkRules: Sendable {
    package enum State: Equatable, Sendable {
        /// No cable or no address.
        case away
        /// It is not certain yet where we are. Nothing may go out.
        case recognising
        /// In the network with this `id`.
        case here(String)
    }

    /// If the system knows of no router for so long, there is none.
    static let waitsForNone = 5 * FrameTime.second
    /// If it knows of one that does not answer for so long, it is as if there were none.
    static let waitsForAnswer = 60 * FrameTime.second
    /// A cable that was out for less is the same connection, as long as our address is the same. On a stage,
    /// a cable that somebody has pulled must not cost more than that.
    ///
    /// **This is the one case in which something goes out where nobody has allowed it:** into another network
    /// with the same address of ours, within this time. It ends as soon as another router answers: after 1.5
    /// seconds if that takes two (calculated, looking twice per second). If there is none, after 5 seconds.
    static let forgivesCable = 60 * FrameTime.second
    static let limit = 100

    /// Counts up with every connection. 0: there has not been any yet.
    package private(set) var connection = 0
    package private(set) var state = State.away
    package private(set) var networks: [KnownNetwork]
    /// Whether anybody wants to send at all.
    package var wantsToSend: Bool
    /// `false`: somebody has decided for this computer that sound may go out in every network, also in one
    /// that is not known yet. For computers that never go elsewhere. Only a «no» still counts there. It is
    /// not about the clock.
    package var asksFirst = true

    /// The last address of ours, also after the cable is out.
    private var address: UInt32?
    /// Since when it has been recognising, or since when the cable is back.
    private var since: Int64 = 0
    /// Where we were when the cable went out, and when that was.
    private var before = State.away
    private var awaySince: Int64 = 0
    /// The cable was out for a moment. Everything goes on, but the router still has to show that it is the
    /// same.
    private var isUnproven = false
    /// Somebody has decided something while this cable was in.
    private var hasAnswered = false
    /// The program was away for a moment, and not the cable, see `resume`.
    private var isSameCable = false

    package init(networks: [KnownNetwork], wantsToSend: Bool) {
        self.networks = networks
        self.wantsToSend = wantsToSend
        cutList()
    }

    /// This program has begun anew, and the one before was in this network until `left`. If our address is
    /// still the same, it goes on there at once, as if the cable had been out for a moment. Without this, the
    /// router would have to answer once more, and the system sometimes asks it only after a minute.
    ///
    /// `isSameCable`: it was in all the time. Then the router need not show either that it is the same.
    package mutating func resume(_ id: String, _ ours: UInt32, left: Int64, isSameCable: Bool) {
        guard connection == 0, state == .away, networks.contains(where: { $0.id == id }) else { return }
        (connection, before, address, awaySince) = (1, .here(id), ours, left)
        self.isSameCable = isSameCable
    }

    // MARK: - What may go out

    /// It is certain that we are there: the router has answered since the cable is in.
    package var isProven: Bool { here != nil && !isUnproven }

    package var here: KnownNetwork? { network(state) }

    /// The same, and while the cable is out for a moment the network where we were. Nothing gets through then
    /// anyway, but when it is back, everything goes on at once.
    package var place: KnownNetwork? { state == .away ? network(before) : here }

    private func network(_ state: State) -> KnownNetwork? {
        guard case .here(let id) = state else { return nil }
        return networks.first { $0.id == id }
    }

    /// Sound and its announcements.
    package var maySend: Bool {
        guard wantsToSend else { return false }
        guard !asksFirst else { return place?.sends == true }
        // Also before it is certain where we are: that can take a minute.
        return (state != .away || before != .away) && place?.sends != false && !mayBeRefused
    }

    /// It is not certain yet where we are, but it could be a network where somebody has said no: our address
    /// would fit there. Then it is worth waiting. If it is another one after all, or if the router does not
    /// answer within a minute, sound goes out.
    private var mayBeRefused: Bool {
        guard state == .recognising, let address else { return false }
        return networks.contains { $0.sends == false && $0.mayContain(address) }
    }

    /// Whoever sends must have allowed that here first. Somebody who only listens can lead the clock all the
    /// same. After every cable it ends: whoever leads has to listen first whether somebody else does by now.
    package var mayLead: Bool {
        guard let here, here.givesClock else { return false }
        return !wantsToSend || maySend
    }

    /// Only then anybody needs the ports of a network clock. Other programs may need them too.
    package var needsClock: Bool { maySend || mayLead }

    // MARK: - What somebody decides

    /// `false`: there is no network at the moment, so there is nothing to decide.
    package mutating func answer(sends: Bool) -> Bool { decide { $0.sends = sends } }
    package mutating func lead(_ yes: Bool) -> Bool { decide { $0.givesClock = yes } }

    private mutating func decide(_ change: (inout KnownNetwork) -> Void) -> Bool {
        guard case .here(let id) = state, let i = networks.firstIndex(where: { $0.id == id })
        else { return false }
        change(&networks[i])
        hasAnswered = true
        return true
    }

    /// Somebody has edited the list. The network where we are stays in it, but if it was taken out, nobody
    /// has answered there any more.
    package mutating func replace(_ new: [KnownNetwork]) {
        let here = here
        networks = new
        if let here, !new.contains(where: { $0.id == here.id }) {
            networks.append(KnownNetwork(
                id: here.id, hasRouter: here.hasRouter, range: here.range, lastSeen: here.lastSeen))
        }
        cutList()
    }

    // MARK: - What the system says

    /// The computer was asleep, and nobody knows where it is now.
    package mutating func wokeUp(at now: Int64) {
        if state == .away { forget() } else { begin(at: now) }
    }

    /// The cable is out, and when it comes back that is another connection.
    private mutating func forget() {
        guard before != .away else { return }
        (before, isSameCable) = (.away, false)
        connection += 1
    }

    /// Call it often, also if nothing has changed. `clock`: seconds since 1970.
    package mutating func look(_ new: NetworkSighting, at now: Int64, clock: Int64) {
        guard new.isLinked, let ours = new.address else {
            if state != .away {
                // An answer was meant for this cable. If it comes back into something else, it says nothing.
                (before, state, awaySince, hasAnswered) = (state, .away, now, false)
            } else if now - awaySince >= Self.forgivesCable {
                forget()
            }
            return
        }
        if state == .away {
            if case .here = before, ours == address, now - awaySince < Self.forgivesCable {
                (state, before, since, isUnproven) = (before, .away, now, !isSameCable)
            } else {
                begin(at: now)
            }
            isSameCable = false
        } else if ours != address {
            begin(at: now)
        }
        address = ours
        recognise(new, ours, at: now, clock)
    }

    private mutating func begin(at now: Int64) {
        connection += 1
        (state, before, since, isUnproven, hasAnswered) = (.recognising, .away, now, false, false)
    }

    private mutating func recognise(_ new: NetworkSighting, _ ours: UInt32, at now: Int64, _ clock: Int64) {
        if let (hardware, router) = answered(new.router, at: now) {
            let id = Self.id(hardware, router, new.mask, ours)
            guard state != .here(id) else { return isUnproven = false }
            // Until now it was here without a router. If somebody has decided something in the meantime, that
            // was meant for this network. Only its router was late.
            let meant = hasAnswered && here?.hasRouter == false ? here : nil
            if state != .recognising, !isSamePlace(id) { begin(at: now) }
            isUnproven = false
            enter(id, hasRouter: true, new, ours, clock)
            guard let meant, let i = networks.firstIndex(where: { $0.id == id }) else { return }
            // What was decided here with the router counts more.
            networks[i].sends = networks[i].sends ?? meant.sends
            networks[i].givesClock = networks[i].givesClock || meant.givesClock
            hasAnswered = true
            return
        }
        // A router that no longer answers changes nothing, as long as the cable was in all the time.
        guard state == .recognising || isUnproven && here?.hasRouter == true else { return }
        let patience = new.router == .none ? Self.waitsForNone : Self.waitsForAnswer
        guard now - since >= patience else { return }
        if state != .recognising { begin(at: now) }
        enter(Self.id("", "", new.mask, ours), hasRouter: false, new, ours, clock)
    }

    /// The cable was in all the time, and only its router was late. If nobody has to be asked, that is no
    /// reason to stop.
    private func isSamePlace(_ id: String) -> Bool {
        !asksFirst && !isUnproven && here?.hasRouter == false && maySend
            && networks.first { $0.id == id }?.sends != false
    }

    /// The router, if it is certain that it has answered in this network.
    private func answered(_ router: NetworkSighting.Router, at now: Int64) -> (String, String)? {
        switch router {
        case .known(let hardware, let address): (hardware, address)
        // The system counts in whole seconds.
        case .heard(let hardware, let address, let age) where now - age >= since + FrameTime.second:
            (hardware, address)
        case .none, .expected, .heard: nil
        }
    }

    private mutating func enter(
        _ id: String, hasRouter: Bool, _ new: NetworkSighting, _ ours: UInt32, _ clock: Int64
    ) {
        state = .here(id)
        let range = "\(IPv4.text(ours & new.mask))/\(new.mask.nonzeroBitCount)"
        if let i = networks.firstIndex(where: { $0.id == id }) {
            (networks[i].range, networks[i].lastSeen) = (range, clock)
        } else {
            networks.append(KnownNetwork(id: id, hasRouter: hasRouter, range: range, lastSeen: clock))
        }
        cutList()
    }

    /// The one that was not seen for the longest time goes first, but never the one where we are.
    private mutating func cutList() {
        while networks.count > Self.limit {
            let others = networks.indices.filter { state != .here(networks[$0].id) }
            networks.remove(at: others.min { networks[$0].lastSeen < networks[$1].lastSeen }!)
        }
    }

    // MARK: - Names

    /// The same as in version 0.3.0 for a usual router. Without one, or if its hardware address says nothing,
    /// our own address has to be the same too.
    static func id(_ hardware: String, _ router: String, _ mask: UInt32, _ ours: UInt32) -> String {
        var parts = [hardware.lowercased(), router, IPv4.text(mask)]
        if hardware.isEmpty || isShared(hardware) { parts.append(IPv4.text(ours)) }
        let all = parts.joined(separator: " ")
        let number = all.utf8.reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        let digits = String(number, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    /// Several routers can share an address, so that one can take the place of another. Those addresses come
    /// from a standard, so every house that does it has the same ones: VRRP, HSRP and GLBP.
    static func isShared(_ hardware: String) -> Bool {
        let bytes = hardware.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6 else { return false }
        return bytes.starts(with: [0, 0, 0x5E, 0, 1]) || bytes.starts(with: [0, 0, 0x5E, 0, 2])
            || bytes.starts(with: [0, 0, 0x0C, 0x07, 0xAC]) || bytes.starts(with: [0, 7, 0xB4, 0])
            || bytes.starts(with: [0, 0, 0x0C, 0x9F]) && bytes[4] >= 0xF0
    }
}
