// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 3: sending only where somebody has allowed it. In artificial time, looking twice per second.
@Suite struct NetworkRulesTests {
    private static func hardware(_ bytes: [UInt8]) -> String {
        bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined(separator: ":")
    }

    /// A network that somebody can plug a cable into.
    private struct Place {
        var ours = "192.0.2.7"
        var mask = "255.255.255.0"
        /// The last byte of its hardware address. `nil`: there is none.
        var router: UInt8?
        /// So many seconds after the cable the system knows that there is one, and then who it is.
        var expectedAfter = 0.0
        var knownAfter = 0.5
        /// A router whose address several devices share.
        var isShared = false
        /// macOS never says who the router is, but from this second on it is in the table of neighbours.
        var heardAfter: Double?
        /// An old entry, from so many seconds before the cable went in.
        var staleBy: Double?

        func sighting(after seconds: Double, routerIsOn: Bool) -> NetworkSighting {
            var one = NetworkSighting(isLinked: true, address: address(ours), mask: address(mask))
            guard let router, seconds >= expectedAfter else { return one }
            let bytes = isShared ? [0, 0, 0x5E, 0, 1, router] : [0, 0, 0x5E, 0, 0x53, router]
            if let heardAfter {
                let age = staleBy.map { seconds + $0 } ?? seconds - heardAfter
                one.router = age < 0 || !routerIsOn ? .expected
                    : .heard(hardware: hardware(bytes), address: "192.0.2.1", age: Int64(age * 1e9))
                return one
            }
            one.router = seconds >= knownAfter && routerIsOn
                ? .known(hardware: hardware(bytes), address: "192.0.2.1") : .expected
            return one
        }
    }

    /// The computer, its cable, and somebody who answers.
    private final class World {
        var rules: NetworkRules
        private(set) var now = 1_000 * FrameTime.second
        private(set) var place: Place?
        var routerIsOn = true
        private var pluggedAt: Int64 = 0
        /// Whether sound could go out at every look, and in which connection.
        private(set) var sent: [(time: Int64, connection: Int)] = []

        init(_ networks: [KnownNetwork] = [], wantsToSend: Bool = true) {
            rules = NetworkRules(networks: networks, wantsToSend: wantsToSend)
        }

        func plug(into new: Place?) { (place, pluggedAt) = (new, now) }

        func run(_ seconds: Double) {
            for _ in 0..<Int(seconds * 2) {
                now += FrameTime.second / 2
                let since = Double(now - pluggedAt) / 1e9
                let sighting = place?.sighting(after: since, routerIsOn: routerIsOn)
                    ?? NetworkSighting(isLinked: false, address: nil)
                rules.look(sighting, at: now, clock: now / FrameTime.second)
                if rules.maySend { sent.append((now, rules.connection)) }
            }
        }

        /// The program ends and begins again. Only the list is left, as it is in the file.
        func restart() throws {
            let file = try JSONEncoder().encode(rules.networks)
            rules = NetworkRules(
                networks: try JSONDecoder().decode([KnownNetwork].self, from: file),
                wantsToSend: rules.wantsToSend)
            (pluggedAt, sent) = (now - 3600 * FrameTime.second, [])
        }

        func forget() { sent = [] }
        var isAsking: Bool { rules.here.map { $0.sends == nil } ?? false }
    }

    private let home = Place(router: 1)
    private let hall = Place(ours: "198.51.100.7", router: 2)
    /// A console at the end of a cable, with the same fixed address of ours as at home.
    private let console = Place()

    // MARK: Asking

    @Test("Unknown: nothing goes out until somebody answers, and the answer stays") func asks() throws {
        let world = World()
        world.plug(into: home)
        world.run(60)
        #expect(world.sent.isEmpty && world.isAsking && !world.rules.needsClock)
        #expect(world.rules.here?.range == "192.0.2.0/24" && world.rules.here?.hasRouter == true)
        #expect(world.rules.answer(sends: true) && world.rules.maySend && world.rules.needsClock)
        try world.restart()
        #expect(!world.rules.maySend && !world.rules.answer(sends: true))
        world.run(1)
        #expect(world.rules.maySend && world.rules.networks.count == 1)
        // «Not here» stays too, and asks nobody again. The connection is the same, so it may fade out.
        let connection = world.rules.connection
        #expect(world.rules.answer(sends: false) && !world.rules.maySend)
        #expect(world.rules.connection == connection && !world.isAsking)
        try world.restart()
        world.run(60)
        #expect(world.sent.isEmpty && !world.isAsking && !world.rules.needsClock)
    }

    @Test("Ten times from one network to another: always the right answer") func backAndForth() {
        let world = World()
        for place in [home, hall] {
            world.plug(into: place)
            world.run(10)
            _ = world.rules.answer(sends: place.router == 1)
        }
        for _ in 0..<10 {
            world.plug(into: home)
            world.run(5)
            #expect(world.rules.maySend)
            world.forget()
            world.plug(into: hall)
            world.run(5)
            #expect(world.sent.isEmpty && !world.isAsking)
        }
        #expect(world.rules.networks.count == 2)
    }

    @Test("Nobody wants to send: no question about it, and the clock is another matter") func onlyListens() {
        let world = World(wantsToSend: false)
        world.plug(into: home)
        world.run(10)
        #expect(!world.rules.maySend && !world.rules.mayLead && !world.rules.needsClock)
        #expect(world.rules.lead(true) && world.rules.mayLead && world.rules.needsClock)
        // Now somebody wants to send as well. The clock waits until that is allowed too.
        world.rules.wantsToSend = true
        #expect(!world.rules.mayLead && !world.rules.needsClock)
        _ = world.rules.answer(sends: false)
        #expect(!world.rules.mayLead)
        _ = world.rules.answer(sends: true)
        #expect(world.rules.mayLead && world.rules.maySend)
    }

    // MARK: The cable

    @Test("Out for 5 and for 59 seconds: at once as before. Longer: only when it is certain", arguments: [
        5.0, 59, 61, 3600,
    ])
    func cable(seconds: Double) throws {
        let world = World()
        var slow = home
        (slow.expectedAfter, slow.knownAfter) = (1, 3)
        world.plug(into: slow)
        world.run(10)
        _ = world.rules.answer(sends: true)
        let connection = world.rules.connection
        world.plug(into: nil)
        world.run(seconds)
        // As long as it is out for a moment only, nothing is taken back. After a minute it is.
        #expect(world.rules.maySend == (seconds < 60) && world.rules.here == nil && !world.rules.mayLead)
        world.forget()
        let back = world.now
        world.plug(into: slow)
        world.run(10)
        let waited = Double(try #require(world.sent.first).time - back) / 1e9
        #expect(waited == (seconds < 60 ? 0.5 : 3), "\(waited)")
        #expect((world.rules.connection == connection) == (seconds < 60))
    }

    /// Measured once with a real cable and DHCP. It was out for 15.1 seconds. After 4.8 more there was an
    /// address, and with it the router. After 3.46 seconds macOS took the address away again, with the cable
    /// in, and gave the same one back 2.64 seconds later.
    @Test("A real cable: the address comes, goes and comes back, and nobody is asked") func realCable() {
        var rules = NetworkRules(networks: [], wantsToSend: true)
        var now = 1_000 * FrameTime.second
        let there = home.sighting(after: 9, routerIsOn: true)
        let (out, bare) = (
            NetworkSighting(isLinked: false, address: nil), NetworkSighting(isLinked: true, address: nil))
        /// Whether it could send, had it been possible, at every look, and where it was in the end.
        func run(_ seconds: Double, _ sighting: NetworkSighting) -> Bool {
            var may = true
            for _ in 0..<Int((seconds / 0.02).rounded()) {
                now += FrameTime.second / 50
                rules.look(sighting, at: now, clock: 0)
                may = may && rules.maySend
            }
            return may
        }
        _ = run(10, there)
        let isAnswered = rules.answer(sends: true)
        #expect(isAnswered)
        for (seconds, sighting, isHere) in [
            (15.1, out, false), (4.8, bare, false), (3.46, there, true), (2.64, bare, false),
            (60, there, true),
        ] {
            let couldSend = run(seconds, sighting)
            #expect(couldSend && (rules.here != nil) == isHere, "\(seconds)")
        }
        #expect(rules.connection == 1 && rules.networks.count == 1)
    }

    /// The five seconds until it counts as without a router begin with the address, and not with the cable.
    @Test func waitsForTheAddressFirst() {
        var rules = NetworkRules(networks: [], wantsToSend: true)
        let bare = NetworkSighting(isLinked: true, address: nil)
        for second in 1...30 as ClosedRange<Int64> {
            rules.look(bare, at: second * FrameTime.second, clock: 0)
        }
        #expect(rules.state == .away && rules.networks.isEmpty)
        let there = console.sighting(after: 9, routerIsOn: true)
        for second in 31...35 as ClosedRange<Int64> {
            rules.look(there, at: second * FrameTime.second, clock: 0)
        }
        #expect(rules.state == .recognising)
        rules.look(there, at: 36 * FrameTime.second, clock: 0)
        #expect(rules.here?.hasRouter == false)
    }

    /// The address is the same, and the cable was out for a moment only. That is the one case in which
    /// something goes out in a network that nobody has allowed, until its router shows itself.
    @Test("Quickly into another network with the same address") func quicklyElsewhere() {
        var other = home
        (other.router, other.knownAfter) = (9, 2)
        // Looking twice per second, so half a second more than the rule says.
        for (place, atMost) in [(other, 2.0), (console, 5)] {
            let world = World()
            world.plug(into: home)
            world.run(10)
            _ = world.rules.answer(sends: true)
            let connection = world.rules.connection
            world.plug(into: nil)
            world.run(5)
            world.forget()
            world.plug(into: place)
            world.run(120)
            let seconds = Double(world.sent.count) / 2
            print("Into another network with the same address: it goes on for \(seconds.text()) s at most")
            #expect(seconds <= atMost && world.isAsking && world.rules.connection == connection + 1)
        }
    }

    @Test("Asleep: nothing before it is certain where we are") func sleep() {
        var other = home
        other.router = 9
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.forget()
        world.rules.wokeUp(at: world.now)
        #expect(!world.rules.maySend)
        world.plug(into: other)
        world.run(60)
        #expect(world.sent.isEmpty && world.isAsking)
        // Asleep while the cable was out: that it was only for a moment means nothing then.
        world.plug(into: home)
        world.run(10)
        world.plug(into: nil)
        world.run(1)
        world.rules.wokeUp(at: world.now)
        world.forget()
        world.plug(into: other)
        world.run(60)
        #expect(world.sent.isEmpty)
    }

    // MARK: The router

    @Test("The router fails and comes back, while the cable is in") func routerFails() throws {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        let connection = world.rules.connection
        world.forget()
        world.routerIsOn = false
        world.run(3600)
        world.routerIsOn = true
        world.run(60)
        #expect(world.sent.count == 7320 && world.rules.connection == connection)
        // Without a router, a restart cannot know whether it is the same place.
        world.routerIsOn = false
        try world.restart()
        world.run(60)
        #expect(world.sent.isEmpty && !world.rules.maySend)
    }

    @Test("A router that is late: no question before, and the question goes by itself", arguments: [
        4.0, 20, 300,
    ])
    func lateRouter(seconds: Double) throws {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.plug(into: nil)
        world.run(100)
        world.forget()
        var late = home
        late.knownAfter = seconds
        world.plug(into: late)
        world.run(min(seconds, 60) - 0.5)
        #expect(world.rules.state == .recognising && !world.isAsking)
        // After a minute it asks. But nobody has to answer.
        world.run(seconds)
        #expect(world.rules.maySend && !world.isAsking)
        #expect(try #require(world.sent.first).time >= world.now - Int64((seconds + 0.5) * 1e9))
    }

    /// The system names a router that never answers, for example with a fixed address at the end of a cable.
    @Test("A router that never answers: after a minute it asks") func silentRouter() {
        var place = home
        place.knownAfter = .infinity
        let world = World()
        world.plug(into: place)
        world.run(60)
        #expect(world.rules.state == .recognising)
        world.run(1)
        #expect(world.isAsking && world.rules.here?.hasRouter == false && world.sent.isEmpty)
        _ = world.rules.answer(sends: true)
        world.run(600)
        #expect(world.rules.maySend && world.rules.connection == 1)
    }

    /// It was allowed without a router. Then one appears that nobody knows.
    @Test("An unknown router appears: it stops, unless somebody has just answered")
    func routerAppears() throws {
        var place = console
        place.router = 5
        (place.expectedAfter, place.knownAfter) = (20, 21)
        let world = World()
        world.plug(into: place)
        world.run(10)
        #expect(world.isAsking && world.rules.here?.hasRouter == false)
        // The answer was given at this cable, so it was meant for this network.
        _ = world.rules.answer(sends: true)
        _ = world.rules.lead(true)
        world.run(30)
        #expect(world.rules.here?.hasRouter == true && world.rules.maySend && world.rules.mayLead)
        // The next time, another router appears in a network without one that looks the same.
        world.plug(into: nil)
        world.run(100)
        place.router = 6
        world.plug(into: place)
        world.run(15)
        #expect(world.rules.maySend && world.rules.here?.hasRouter == false)
        world.run(30)
        #expect(!world.rules.maySend && world.isAsking && world.rules.here?.hasRouter == true)
    }

    /// The answer was given without a router. Then the cable was out for a moment, and comes back into
    /// something that has one. Nobody has ever been asked about that.
    @Test func answerStaysWithItsCable() {
        let world = World()
        world.plug(into: console)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.plug(into: nil)
        world.run(5)
        world.plug(into: home)
        world.run(10)
        #expect(world.isAsking && !world.rules.maySend && world.rules.here?.hasRouter == true)
    }

    /// The other way round: allowed with a router, and then something without one, with the same address of
    /// ours. Perhaps the router is only broken. If it comes back, it goes on, and nobody has to press
    /// anything.
    @Test func routerDoesNotComeBack() {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.plug(into: nil)
        world.run(5)
        world.plug(into: console)
        world.run(10)
        #expect(world.isAsking && !world.rules.maySend && world.rules.here?.hasRouter == false)
        world.forget()
        world.run(600)
        #expect(world.sent.isEmpty)
        world.plug(into: home)
        world.run(2)
        #expect(!world.isAsking && world.rules.maySend)
    }

    // MARK: The order in which everything is switched on

    /// Reported once: the computer was on before the console and the router. After a restart of the computer
    /// everything worked.
    @Test("The computer first, then the router after 90 seconds: it sends, and nobody has to do anything")
    func computerFirst() throws {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        try world.restart()
        // No cable, then nobody who gives an address, so it chooses one itself.
        world.plug(into: nil)
        world.run(10)
        world.plug(into: Place(ours: "169.254.7.7", mask: "255.255.0.0"))
        world.run(20)
        #expect(world.sent.isEmpty && world.isAsking)
        // Then its own address from last time, but the router does not answer yet.
        var late = home
        late.knownAfter = 60
        world.plug(into: late)
        world.run(59)
        #expect(world.sent.isEmpty && world.rules.state == .recognising)
        world.run(2)
        #expect(world.rules.maySend && !world.isAsking)
    }

    /// In one case macOS stops asking for the hardware address of the router, and never names it.
    @Test("macOS never names the router, but somebody has heard from it: the same network as always")
    func heardOnly() throws {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        let id = world.rules.here?.id
        for seconds in [2.0, 90] {
            try world.restart()
            var silent = home
            silent.heardAfter = seconds
            world.plug(into: silent)
            world.run(seconds + 3)
            #expect(world.rules.here?.id == id && world.rules.maySend, "\(seconds)")
        }
        #expect(world.rules.networks.count(where: \.hasRouter) == 1)
    }

    @Test("What was heard before the cable went in may be the router of another network") func heardBefore() {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.plug(into: nil)
        world.run(100)
        world.forget()
        // The same address at another place, and the old entry is still there.
        var other = home
        (other.heardAfter, other.staleBy) = (0, 3)
        world.plug(into: other)
        world.run(120)
        #expect(world.sent.isEmpty && world.isAsking && world.rules.here?.hasRouter == false)
    }

    // MARK: Nobody is asked

    @Test("Without asking: it may send at once, everywhere, and the router can be as late as it likes")
    func neverAsks() throws {
        for late in [0.5, 20, 90, .infinity] {
            let world = World()
            world.rules.asksFirst = false
            var place = home
            place.knownAfter = late
            world.plug(into: place)
            world.run(300)
            // From the first look on, and always in the same connection: nothing ever pauses.
            #expect(world.sent.count == 600 && Set(world.sent.map(\.connection)).count == 1, "\(late)")
            // The clock is another matter.
            #expect(!world.rules.mayLead && world.rules.networks.allSatisfy { $0.sends == nil })
            // Asking again: nobody has answered here.
            world.rules.asksFirst = true
            #expect(!world.rules.maySend && world.isAsking)
        }
        let world = World(wantsToSend: false)
        world.rules.asksFirst = false
        world.plug(into: home)
        world.run(10)
        #expect(!world.rules.maySend && !world.rules.needsClock)
        world.plug(into: nil)
        world.run(100)
        world.rules.wantsToSend = true
        #expect(!world.rules.maySend)
    }

    @Test("Without asking, a «no» still counts as soon as it is certain where we are") func noStillCounts() {
        for late in [0.5, 20, 90] {
            let world = World()
            world.plug(into: home)
            world.run(10)
            _ = world.rules.answer(sends: false)
            world.rules.asksFirst = false
            #expect(!world.rules.maySend)
            world.plug(into: nil)
            world.run(100)
            world.forget()
            var place = home
            place.knownAfter = late
            world.plug(into: place)
            world.run(late + 0.5)
            // Our address fits into the network of the no, so it waits until it is certain. But a router that
            // says nothing for a minute is as if there were none.
            #expect(world.sent.count <= max(0, Int((late - 60) * 2) + 1), "\(late)")
            world.forget()
            world.run(300)
            #expect(world.sent.isEmpty && !world.rules.maySend, "\(late)")
        }
    }

    @Test("Without asking, it only waits where a «no» could count. Everywhere else it sends at once")
    func waitsOnlyInDoubt() {
        for (ours, mask, waits) in [
            ("192.0.2.7", "255.255.255.0", true), ("192.0.2.99", "255.255.255.0", true),
            // The system does not know yet how large the network is.
            ("192.0.2.7", "0.0.0.0", true), ("198.51.100.7", "255.255.255.0", false),
        ] {
            let world = World()
            world.plug(into: home)
            world.run(10)
            _ = world.rules.answer(sends: false)
            world.rules.asksFirst = false
            world.plug(into: nil)
            world.run(100)
            world.forget()
            // Another network, with another router.
            world.plug(into: Place(ours: ours, mask: mask, router: 5, knownAfter: 4))
            world.run(3)
            #expect(world.sent.isEmpty == waits && world.rules.state == .recognising, "\(ours)")
            world.run(10)
            #expect(world.rules.maySend && world.rules.here?.sends == nil, "\(ours)")
        }
        // Whoever has never said no anywhere never waits.
        let world = World()
        world.rules.asksFirst = false
        world.plug(into: Place(router: 5, knownAfter: 30))
        world.run(0.5)
        #expect(world.sent.count == 1)
        func network(_ range: String) -> KnownNetwork {
            KnownNetwork(id: "a", hasRouter: true, range: range, lastSeen: 0)
        }
        let ours = address("192.0.2.7")
        #expect(network("192.0.0.0/16").mayContain(ours) && !network("192.0.2.8/29").mayContain(ours))
        #expect(network("192.0.2.7/32").mayContain(ours) && !network("192.0.2.6/32").mayContain(ours))
        for unknown in ["", "192.0.2.0", "192.0.2.0/", "192.0.2.0/33", "x/24", "198.51.100.0/0"] {
            #expect(network(unknown).mayContain(ours), "\(unknown)")
        }
    }

    // MARK: The same address elsewhere

    @Test("Allowed at home with a router: it does not count at a console with the same fixed address")
    func sameFixedAddress() throws {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        for restarts in [false, true] {
            if restarts { try world.restart() }
            world.plug(into: nil)
            world.run(100)
            world.forget()
            world.plug(into: console)
            world.run(60)
            #expect(world.sent.isEmpty && world.isAsking && world.rules.here?.hasRouter == false)
        }
    }

    @Test("Without a router: the same address is the same network, another one is not") func withoutRouter() {
        let world = World()
        var place = Place(ours: "169.254.1.8", mask: "255.255.0.0")
        world.plug(into: place)
        world.run(4.5)
        #expect(world.rules.state == .recognising)
        world.run(1)
        #expect(world.isAsking && world.rules.here?.range == "169.254.0.0/16")
        _ = world.rules.answer(sends: true)
        world.forget()
        // It chooses another address by itself, while the cable is in.
        place.ours = "169.254.2.9"
        world.plug(into: place)
        world.run(60)
        #expect(world.sent.isEmpty && world.isAsking)
        place.ours = "169.254.1.8"
        world.plug(into: place)
        world.run(10)
        #expect(world.rules.maySend)
    }

    @Test("Routers whose address many houses have: our own one has to be the same too") func sharedRouters() {
        let world = World()
        var place = Place(router: 1, isShared: true)
        world.plug(into: place)
        world.run(10)
        _ = world.rules.answer(sends: true)
        world.plug(into: nil)
        world.run(100)
        world.forget()
        place.ours = "192.0.2.99"
        world.plug(into: place)
        world.run(60)
        #expect(world.sent.isEmpty && world.isAsking)
        // Behind a usual router our own address may change.
        var usual = home
        world.plug(into: usual)
        world.run(10)
        _ = world.rules.answer(sends: true)
        usual.ours = "192.0.2.99"
        world.plug(into: usual)
        world.run(10)
        #expect(world.rules.maySend && world.rules.networks.count == 3)
        for bytes in [[0, 0, 0x5E, 0, 1, 7], [0, 0, 0x5E, 0, 2, 7], [0, 0, 0x0C, 7, 0xAC, 1],
                      [0, 0, 0x0C, 0x9F, 0xF0, 1], [0, 7, 0xB4, 0, 1, 1]] as [[UInt8]] {
            #expect(NetworkRules.isShared(Self.hardware(bytes)))
            // Not every system writes the zeros.
            #expect(NetworkRules.isShared(bytes.map { String($0, radix: 16) }.joined(separator: ":")))
        }
        for bytes in [
            [0, 0, 0x5E, 0, 0x53, 7], [0, 0, 0x0C, 0x9F, 0xE0, 1], [2, 0, 0x5E, 0, 1, 7],
        ] as [[UInt8]] {
            #expect(!NetworkRules.isShared(Self.hardware(bytes)))
        }
        #expect(!NetworkRules.isShared("") && !NetworkRules.isShared("x"))
    }

    // MARK: The list

    @Test("From version 0.3.0: the clock stays allowed, but waits for the answer about sending")
    func from030() {
        // Exactly the number that 0.3.0 has made of it.
        let hardware = Self.hardware([0, 0, 0x5E, 0, 0x53, 1])
        let old = [hardware, "192.0.2.1", "255.255.255.0"].joined(separator: " ").utf8
            .reduce(UInt64(0xCBF2_9CE4_8422_2325)) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
        let id = String(repeating: "0", count: 16 - String(old, radix: 16).count) + String(old, radix: 16)
        let world = World(KnownNetwork.from030([id]))
        world.plug(into: home)
        world.run(60)
        #expect(world.rules.networks.count == 1 && world.isAsking && !world.rules.mayLead)
        #expect(world.rules.here?.range == "192.0.2.0/24")
        _ = world.rules.answer(sends: true)
        #expect(world.rules.mayLead)
    }

    @Test("Edited, taken out, and never more than a hundred") func list() {
        let world = World()
        world.plug(into: home)
        world.run(10)
        _ = world.rules.answer(sends: true)
        let here = world.rules.here!
        world.rules.replace([])
        #expect(world.isAsking && !world.rules.maySend && world.rules.networks.map(\.id) == [here.id])
        world.rules.replace([here])
        #expect(world.rules.maySend)
        let many = (0..<150).map {
            KnownNetwork(
                id: "\($0)", hasRouter: true, range: "", lastSeen: Int64(1_000_000 + $0), sends: true)
        }
        // Where we are stays, even if it was not seen for longer than all others.
        world.rules.replace(many + [here])
        #expect(world.rules.networks.count == 100 && world.rules.maySend)
        let left = Set(world.rules.networks.map(\.id))
        #expect(!left.contains("50") && left.contains("51"))
        #expect(NetworkRules(networks: many, wantsToSend: true).networks.count == 100)
    }

    /// Cables, routers, sleep and answers at random. Whatever happens, sound only goes out where it was
    /// allowed.
    @Test("At random: never where nobody has allowed it") func atRandom() {
        var random = SeededRandom(31)
        var (heard, stale) = (Place(router: 7), Place(router: 8))
        (heard.heardAfter, stale.heardAfter, stale.staleBy) = (3, 0, 1)
        let places = [
            home, hall, console, Place(router: 9), Place(router: 1, isShared: true), heard, stale, nil,
        ]
        for _ in 0..<200 {
            let world = World()
            var allowed: Set<String> = []
            for _ in 0..<60 {
                switch Int.random(in: 0..<6, using: &random) {
                case 0, 1: world.plug(into: places.randomElement(using: &random)!)
                case 2: world.routerIsOn.toggle()
                case 3: world.rules.wokeUp(at: world.now)
                default:
                    guard let id = world.rules.here?.id else { break }
                    let yes = Bool.random(using: &random)
                    _ = world.rules.answer(sends: yes)
                    if yes { allowed.insert(id) } else { allowed.remove(id) }
                }
                let hadAnswer = world.rules.here
                world.run([0.5, 2, 10, 70].randomElement(using: &random)!)
                // An answer without a router may have gone over to the router that came after it.
                if let hadAnswer, !hadAnswer.hasRouter, allowed.contains(hadAnswer.id),
                   let here = world.rules.here, here.hasRouter, here.sends == true {
                    allowed.insert(here.id)
                }
                #expect(!world.rules.maySend || allowed.contains(world.rules.place!.id))
            }
        }
    }

    /// Cable, address, router and login in every order, with pauses in between. In the end it always sends,
    /// and before that never where nobody has allowed it.
    @Test("At random: whatever comes first, in the end it sends", arguments: [true, false])
    func anyOrder(asksFirst: Bool) throws {
        var random = SeededRandom(330)
        for round in 0..<2000 {
            let world = World()
            world.plug(into: home)
            world.run(5)
            _ = world.rules.answer(sends: true)
            let id = world.rules.here!.id
            world.plug(into: nil)
            world.run(100)
            world.rules.asksFirst = asksFirst
            for _ in 0..<Int.random(in: 0...8, using: &random) {
                var place = home
                place.knownAfter = [0.5, 4, 30, 61, 200].randomElement(using: &random)!
                place.expectedAfter = Bool.random(using: &random) ? 0 : min(place.knownAfter, 3)
                if Bool.random(using: &random) { place.heardAfter = place.knownAfter }
                let alone = Place(ours: "169.254.7.\(Int.random(in: 1...9, using: &random))", mask: "255.255.0.0")
                world.plug(into: [place, alone, nil].randomElement(using: &random)!)
                if Int.random(in: 0..<4, using: &random) == 0 { try world.restart() }
                if Int.random(in: 0..<4, using: &random) == 0 { world.rules.wokeUp(at: world.now) }
                world.rules.asksFirst = asksFirst
                world.run([0.5, 3, 12, 65, 130].randomElement(using: &random)!)
                #expect(!asksFirst || !world.rules.maySend || world.rules.place?.id == id, "\(round)")
            }
            var last = home
            (last.expectedAfter, last.knownAfter) = (3, 90)
            if Bool.random(using: &random) { last.heardAfter = 90 }
            world.plug(into: last)
            world.run(93)
            #expect(world.rules.maySend && world.rules.here?.id == id, "\(round)")
        }
    }
    /// A computer that has never been told by macOS who its router is, and hears nothing new from it. That is
    /// what we have seen with a console that came last.
    private func lateConsole() -> (world: World, place: Place, id: String) {
        let world = World()
        var place = home
        place.heardAfter = 2
        world.plug(into: place)
        world.run(5)
        _ = world.rules.answer(sends: true)
        return (world, place, world.rules.here!.id)
    }

    @Test("Begun anew: it goes on at once where it was, although the router says nothing new")
    func resumes() throws {
        // Without a hint it takes a minute, and then it asks. That was so until version 0.3.3.
        let (old, _, _) = lateConsole()
        #expect(old.rules.isProven)
        try old.restart()
        old.run(59)
        #expect(old.sent.isEmpty && old.rules.state == .recognising)
        old.run(3)
        #expect(old.isAsking)

        let (world, place, id) = lateConsole()
        let left = world.now
        try world.restart()
        world.run(0)
        world.rules.resume(id, address(place.ours), left: left, isSameCable: true)
        #expect(!world.rules.isProven)
        world.run(0.5)
        #expect(world.sent.count == 1 && world.rules.here?.id == id && world.rules.isProven)
        // And it stays there, because the cable was in all the time.
        world.run(600)
        #expect(world.sent.count == 1201 && world.rules.here?.id == id && world.rules.connection == 1)
        // Another router answers after all. Then it is over at once.
        var other = place
        (other.router, other.heardAfter) = (9, 601)
        world.plug(into: other)
        world.forget()
        world.run(603)
        #expect(!world.rules.maySend && world.isAsking && world.rules.connection == 2)
    }

    @Test("Begun anew, but the cable may have been out: then it must show within a minute that it is there")
    func resumesUnproven() throws {
        let (world, place, id) = lateConsole()
        let left = world.now
        try world.restart()
        world.rules.resume(id, address(place.ours), left: left, isSameCable: false)
        world.run(1)
        #expect(world.rules.maySend && !world.rules.isProven)
        world.run(62)
        #expect(!world.rules.maySend)
    }

    @Test("Begun anew elsewhere, too late, or where nobody has allowed it: nothing goes out")
    func resumesNot() throws {
        for what in ["address", "late", "unknown", "refused", "elsewhere", "twice"] {
            let (world, place, id) = lateConsole()
            if what == "refused" { _ = world.rules.answer(sends: false) }
            let left = world.now - (what == "late" ? 60 * FrameTime.second : 0)
            try world.restart()
            let ours = address(what == "address" ? "192.0.2.8" : place.ours)
            if what == "twice" { world.run(1) }
            world.rules.resume(what == "unknown" ? "x" : id, ours, left: left, isSameCable: true)
            if what == "elsewhere" { world.plug(into: hall) }
            world.run(5)
            #expect(world.sent.isEmpty, "\(what)")
            if what == "refused" { #expect(world.rules.here?.sends == false) }
            // Somebody has taken it out of the list. Then it looks where it is, and does not wait for ever.
            if what == "unknown" {
                world.run(60)
                #expect(world.isAsking)
            }
        }
        // The hint only counts for the first cable.
        let (world, place, id) = lateConsole()
        let left = world.now
        try world.restart()
        world.rules.resume(id, address(place.ours), left: left, isSameCable: true)
        world.run(1)
        world.plug(into: nil)
        world.run(5)
        world.plug(into: place)
        world.run(0.5)
        #expect(world.rules.maySend && !world.rules.isProven)
    }
}
