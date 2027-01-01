// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// **The only way for a test to get a `NetworkWatch`.** The real one would look at the network of whoever
/// runs the tests. This one only knows what a test pretends.
final class PretendedNetwork: Sendable {
    struct Content {
        var place = NetworkPlace.now(Loopback.interface)
        var isLinked = true
        /// The last byte of the hardware address of the router. `nil`: there is none.
        var router: UInt8? = 1
        var isWiFi = false
        var slept: Int64 = 0
        /// The system takes so many seconds to answer.
        var hangsFor = 0.0
        /// If it is there, the router is in this file, for a test with two processes.
        var routerFile: String?
        var boot: String? = "first"
        var link: String? = "1"
    }
    let content = Mutex(Content())

    func change(_ change: (inout Content) -> Void) { content.withLock { change(&$0) } }

    var router: UInt8? {
        let (router, file) = content.withLock { ($0.router, $0.routerFile) }
        guard let file else { return router }
        return (try? String(contentsOfFile: file, encoding: .utf8)).flatMap { UInt8($0) }
    }

    func watch(
        _ clock: NetworkClock, _ networks: [KnownNetwork] = [], wantsToSend: Bool = true,
        left: LeftPlace? = nil
    ) -> NetworkWatch {
        Loopback.mustBeLoopback(Loopback.interface)
        return NetworkWatch(
            NetworkWatch.Setup(
                interface: Loopback.interface, place: { _ in self.content.withLock(\.place) },
                sighting: { _, ours in self.sighting(ours) },
                isWiFi: { _ in self.content.withLock(\.isWiFi) },
                slept: { self.content.withLock(\.slept) }, secondsSince1970: { 1_798_761_600 },
                link: { _ in self.content.withLock(\.link) }, boot: { self.content.withLock(\.boot) }),
            clock, networks, wantsToSend, left: left)
    }

    private func sighting(_ ours: UInt32?) -> NetworkSighting {
        let pause = content.withLock(\.hangsFor)
        if pause > 0 { usleep(UInt32(pause * 1e6)) }
        let router = router
        return content.withLock { content in
            var one = NetworkSighting(isLinked: content.isLinked, address: ours, mask: address("255.0.0.0"))
            let bytes = router.map { [0, 0, 0x5E, 0, 0x53, $0] as [UInt8] }
            if let bytes {
                let hardware = bytes.map { String($0, radix: 16) }.joined(separator: ":")
                one.router = .known(hardware: hardware, address: "192.0.2.1")
            }
            return one
        }
    }
}

/// Counts how often somebody was told.
private final class Counter: Sendable {
    private let count = Atomic(0)
    @Sendable func add() { count.add(1, ordering: .relaxed) }
    var value: Int { count.load(ordering: .relaxed) }
}

/// The lock alone, with a clock that only a test moves.
@Suite struct SendPermitTests {
    private final class Time: Sendable { let now = Atomic<Int64>(1_000_000_000_000) }
    private let time = Time()
    private let permit: SendPermit

    init() { permit = SendPermit { [time] in time.now.load(ordering: .relaxed) } }

    private func pass(_ seconds: Double) { time.now.add(Int64(seconds * 1e9), ordering: .relaxed) }

    @Test("Closed until somebody opens it, and again after three seconds") func closesByItself() throws {
        #expect(permit.ticket(for: .sound) == nil && permit.ticket(for: .clock) == nil)
        permit.set(connection: 1, sound: true, clock: false)
        let ticket = try #require(permit.ticket(for: .sound))
        #expect(ticket.isValid && ticket.connection == 1 && permit.ticket(for: .clock) == nil)
        for _ in 0..<100 {
            pass(2.9)
            #expect(ticket.isValid)
            permit.set(connection: 1, sound: true, clock: false)
        }
        // The computer sleeps, or this program is halted. The first packet after that is faster than the
        // watch.
        pass(3.1)
        #expect(!ticket.isValid && permit.ticket(for: .sound)?.isValid == false)
        // Everything is as before.
        permit.set(connection: 1, sound: true, clock: false)
        #expect(ticket.isValid && permit.takeLongestPause() == 3_100_000_000)
        #expect(permit.takeLongestPause() == 0)
    }

    @Test("Another network: at once. Somebody says no: half a second to say goodbye") func endings() throws {
        permit.set(connection: 7, sound: true, clock: true)
        let sound = try #require(permit.ticket(for: .sound))
        let clock = try #require(permit.ticket(for: .clock))
        permit.set(connection: 7, sound: false, clock: true)
        #expect(sound.isValid && clock.isValid && permit.ticket(for: .sound) == nil)
        pass(0.4)
        // Saying it again does not make it longer.
        permit.set(connection: 7, sound: false, clock: true)
        #expect(sound.isValid)
        pass(0.2)
        #expect(!sound.isValid && clock.isValid)
        permit.set(connection: 7, sound: true, clock: true)
        #expect(sound.isValid)
        // Even if the same is allowed there.
        permit.set(connection: 8, sound: true, clock: true)
        #expect(!sound.isValid && !clock.isValid && permit.ticket(for: .sound)?.isValid == true)
        permit.set(connection: 9, sound: false, clock: false)
        let last = permit.ticket(for: .clock)
        #expect(last == nil)
        permit.set(connection: 9, sound: true, clock: true)
        let now = try #require(permit.ticket(for: .sound))
        permit.close()
        #expect(!now.isValid && permit.ticket(for: .sound) == nil)
    }

    @Test("Architecture: asking takes no memory") func neverAllocates() throws {
        permit.set(connection: 1, sound: true, clock: false)
        let ticket = try #require(permit.ticket(for: .sound))
        var count = 0
        #expect(AllocationCounter.count { for _ in 0..<10_000 where ticket.isValid { count += 1 } } == 0)
        #expect(count == 10_000)
    }

    @Test("Several services at one interface: the one that we send from, in any order") func services() {
        func service(_ ours: String, _ router: UInt8?) -> NetworkService {
            NetworkService(
                interface: "en99", addresses: [ours], masks: ["255.255.255.0"], named: router.map { _ in "192.0.2.1" },
                hardware: router.map { "0:0:5e:0:53:\($0)" }, router: router.map { _ in "192.0.2.1" })
        }
        var others = service("192.0.2.7", 3)
        others.interface = "en98"
        let (fixed, automatic) = (service("192.0.2.7", nil), service("198.51.100.7", 1))
        for all in [[others, fixed, automatic], [automatic, fixed, others], [fixed, others, automatic]] {
            let one = NetworkSighting.sighting(of: all, at: "en99", address("192.0.2.7"), isLinked: true)
            #expect(one.router == .none && one.mask == address("255.255.255.0"))
            let two = NetworkSighting.sighting(of: all, at: "en99", address("198.51.100.7"), isLinked: true)
            #expect(two.router == .known(hardware: "0:0:5e:0:53:1", address: "192.0.2.1"))
        }
        var silent = automatic
        (silent.hardware, silent.router) = (nil, nil)
        let one = NetworkSighting.sighting(of: [silent], at: "en99", address("198.51.100.7"), isLinked: true)
        #expect(one.router == .expected)
        // Another program has already talked to it.
        let heard = NetworkSighting.sighting(
            of: [silent], at: "en99", address("198.51.100.7"), isLinked: true
        ) { $0 == address("192.0.2.1") ? NeighbourTable.Neighbour(hardware: "00:00:5e:00:53:01", age: 7) : nil }
        #expect(heard.router == .heard(hardware: "00:00:5e:00:53:01", address: "192.0.2.1", age: 7))
        #expect(NetworkSighting.sighting(of: [], at: "en99", 5, isLinked: false)
            == NetworkSighting(isLinked: false, address: 5))
        // Without showing anything about the network of whoever runs the tests.
        #expect(NetworkSighting.now("en99", nil).address == nil)
        #expect(NetworkSighting.now(Loopback.interface, Loopback.address).router == .none)
    }
}

/// Made by hand like the system gives it: a header, an address and a hardware address.
@Suite struct NeighbourTableTests {
    private let router = address("192.0.2.1")
    private let interface: UInt32 = 7
    private let keeps = 1200
    private let now = 1_798_761_600

    private func entry(
        _ ours: UInt32, _ interface: UInt32, _ hardware: [UInt8], expires: Int, name: String = ""
    ) -> [UInt8] {
        var header = rt_msghdr()
        header.rtm_rmx.rmx_expire = Int32(expires)
        var rest: [UInt8] = [16, UInt8(AF_INET), 0, 0]
        rest += [24, 16, 8, 0].map { UInt8(ours >> UInt32($0) & 0xFF) } + [UInt8](repeating: 0, count: 8)
        rest += [20, UInt8(AF_LINK), UInt8(interface & 0xFF), UInt8(interface >> 8), 6]
        rest += [UInt8(name.utf8.count), UInt8(hardware.count), 0] + Array(name.utf8) + hardware
        rest += [UInt8](repeating: 0, count: (4 - rest.count % 4) % 4 + 4)
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + rest.count)
        return withUnsafeBytes(of: header, Array.init) + rest
    }

    private func find(_ table: [UInt8]) -> NeighbourTable.Neighbour? {
        table.withUnsafeBytes {
            NeighbourTable.find(router, on: interface, in: $0, keeps: keeps, now: now)
        }
    }

    @Test("Reads who has answered, when, and where") func reads() {
        let hardware: [UInt8] = [0, 0, 0x5E, 0, 0x53, 0xAF]
        let others = entry(address("192.0.2.2"), 7, [2, 2, 2, 2, 2, 2], expires: now + 5)
            + entry(router, 8, [3, 3, 3, 3, 3, 3], expires: now + 5)
        // It has answered 90 seconds ago. Written exactly like macOS does it, so the network stays the same.
        let right = NeighbourTable.Neighbour(hardware: "00:00:5e:00:53:af", age: 90 * FrameTime.second)
        #expect(find(others + entry(router, 7, hardware, expires: now + 1110)) == right)
        #expect(find(entry(router, 7, hardware, expires: now + 1110, name: "en7") + others) == right)
        #expect(find(others) == nil && find([]) == nil)
        // Nobody has answered yet, or that was too long ago, or it is one of our own.
        for one in [
            entry(router, 7, [], expires: now + 20), entry(router, 7, hardware, expires: now - 1),
            entry(router, 7, hardware, expires: 0), entry(router, 7, hardware, expires: now + 1201),
        ] { #expect(find(one) == nil) }
    }

    @Test("Whatever is in it, it never crashes") func random() {
        var random = SeededRandom(33)
        let whole = entry(router, 7, [0, 0, 0x5E, 0, 0x53, 1], expires: now + 5)
        for _ in 0..<20_000 {
            var table = whole + whole
            for _ in 0..<Int.random(in: 1...6, using: &random) {
                table[Int.random(in: 0..<table.count, using: &random)] = .random(in: 0...255, using: &random)
            }
            _ = find(Array(table.prefix(Int.random(in: 0...table.count, using: &random))))
        }
        // The real one, without showing anything of it.
        #expect(NeighbourTable.neighbour(router, on: 0) == nil)
    }
}

extension LoopbackTests {
    /// SPEC section 3: nothing goes out where nobody has allowed it. Over the loopback interface.
    @Suite struct WatchTests {
        private let port = Loopback.freePort()
        private let one = Loopback.audioGroup(1)

        private func read(_ said: Eavesdropper) -> [Announcement] {
            said.all.compactMap { readAnnouncement($0.bytes) }
        }
        /// Everything that is announced, whoever says it.
        private func announcements(of speaker: Speaker) -> Eavesdropper {
            Eavesdropper(IPv4.text(SendTarget.announcementGroup), speaker.announcementPort)
        }

        @Test("Begun anew within a moment: it knows at once where it is. But not after a sleep or a start")
        func resumes() async throws {
            let network = PretendedNetwork()
            // Without a router it usually takes five seconds until that is certain.
            network.change { $0.router = nil }
            let old = network.watch(LoopbackClocks([]).follower())
            #expect(old.left == nil)
            old.start {}
            #expect(await until(15) { if case .asking = old.status { true } else { false } })
            #expect(old.left == nil, "Nobody has decided anything")
            old.answer(sends: true)
            let (left, networks) = (try #require(old.left), old.networks)
            old.stop()
            #expect(try JSONDecoder().decode(LeftPlace.self, from: JSONEncoder().encode(left)) == left)

            func begins(
                _ change: (inout PretendedNetwork.Content) -> Void,
                _ edit: (inout LeftPlace) -> Void = { _ in }
            ) async -> Bool {
                let before = network.content.withLock(\.self)
                var left = left
                edit(&left)
                network.change(change)
                let new = network.watch(LoopbackClocks([]).follower(), networks, left: left)
                new.start {}
                let isThere = await until(1) { if case .allowed = new.status { true } else { false } }
                new.stop()
                network.change { $0 = before }
                return isThere
            }
            #expect(await begins { _ in })
            // The cable may have been out. Then it goes on too, but the router has to show itself.
            #expect(await begins { $0.link = "2" })
            #expect(await !begins { $0.boot = "second" })
            #expect(await !begins { $0.boot = nil })
            #expect(await !begins { $0.slept = FrameTime.second })
            #expect(await !begins({ _ in }) { $0.interface = "en99" })
            #expect(await !begins({ _ in }) { $0.time -= 61 * FrameTime.second })
            #expect(await !begins({ _ in }) { $0.time += 61 * FrameTime.second })
            #expect(await !begins({ _ in }) { $0.network = "0" })
            // What the system says about this computer, without showing anything of it.
            #expect(LeftPlace.boot()?.count == 36 && LeftPlace.link("en99") == nil)
            #expect(LeftPlace.link(Loopback.interface) == LeftPlace.link(Loopback.interface))
            #expect(LeftPlace.link(Loopback.interface) != nil)
        }

        @Test("An unknown network: not a single packet until somebody answers")
        func asksFirst() async throws {
            let (network, clocks, told) = (PretendedNetwork(), LoopbackClocks([]), Counter())
            let watch = network.watch(clocks.follower())
            let speaker = Speaker { ($0.permit, $0.clock) = (watch.permit, watch.clock) }
            let leader = LoopbackLeader.new(1, clocks.ports) { $0.permit = watch.permit }
            let (here, said) = (Eavesdropper(one, port), announcements(of: speaker))
            let ear = ClockEavesdropper(clocks.ports)
            defer {
                clocks.stop(); leader.stop(); speaker.sender.stop(); watch.stop()
                here.stop(); said.stop(); ear.stop()
            }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            leader.start()
            watch.start(told.add)
            #expect(await until { if case .asking = watch.status { true } else { false } })
            await pause(10)
            #expect(here.count == 0 && said.count == 0 && ear.all().isEmpty)
            #expect(speaker.state() == .notAllowed && leader.status == .off)
            // Nobody needs these ports yet.
            #expect(watch.clock.joins == 0 && watch.networks.count == 1 && told.value >= 1)

            #expect(watch.answer(sends: true))
            #expect(await until { speaker.state() == .sending && here.count > 200 && said.count > 0 })
            #expect(watch.clock.joins > 0 && leader.status == .off && ear.all().isEmpty)
            #expect(watch.giveClock(true))
            #expect(await until { if case .leading = leader.status { true } else { false } })

            // Somebody does not want it here any more: a fade, a goodbye, and nothing after that.
            #expect(watch.answer(sends: false))
            let refused = HostClock.now
            #expect(await until(1) { speaker.state() == .notAllowed && leader.status == .off })
            await pause(1.5)
            let last = here.all.filter { $0.arrival > refused }
            #expect(last.allSatisfy { $0.arrival - refused < 500 * FrameTime.millisecond })
            let end = channel(0, of: 2, here.all.suffix(200).flatMap { $0.samples() })
            #expect(largestStep(end) <= fadingStep(0.4) && end.last == 0)
            #expect(read(said).last?.isDeletion == true && watch.clock.status == .searching)
            #expect(said.all.allSatisfy { $0.arrival - refused < 500 * FrameTime.millisecond })
            if case .refused = watch.status {} else { Issue.record("\(watch.status)") }
        }

        /// Everything as in the first test, but the network under it is another one from one moment to the
        /// next.
        @Test("Into another network: at once, and nobody there hears of us") func anotherNetwork() async {
            let speaker = Speaker()
            let permit = speaker.pretence.permit
            let (here, said) = (Eavesdropper(one, port), announcements(of: speaker))
            defer { speaker.sender.stop(); here.stop(); said.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            permit.move(sound: false, clock: false)
            let moved = HostClock.now
            #expect(await until(1) { speaker.state() == .notAllowed })
            await pause(1.5)
            let late = (here.all + said.all).map { $0.arrival - moved }.max() ?? 0
            let last = (Double(late) / 1e6).text(2)
            print("After the network has changed, the last packet arrived after \(last) ms")
            #expect(late < 5 * FrameTime.millisecond)
            #expect(read(said).allSatisfy { !$0.isDeletion })
            // It is allowed there too: it listens first, as always.
            here.forget()
            permit.move(sound: true, clock: false)
            let begin = HostClock.now
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            #expect(here.all[0].arrival - begin >= 400 * FrameTime.millisecond)
        }

        @Test("Asleep or halted: nothing before the watch has looked") func asleep() async {
            let speaker = Speaker()
            let permit = speaker.pretence.permit
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            permit.sleep(3600)
            let woke = HostClock.now
            await pause(1)
            #expect(here.all.allSatisfy { $0.arrival - woke < 5 * FrameTime.millisecond })
            here.forget()
            // In another network by now, where nobody has allowed anything.
            permit.move(sound: false, clock: false)
            permit.fallSilent(false)
            await pause(1)
            #expect(here.count == 0)
        }

        /// The watch gets no time, but it is still the same network. Up to three seconds nobody notices.
        /// After that it is silent, and goes on at once when the watch is back.
        @Test("The watch is late, but nothing has changed") func lateWatch() async {
            let speaker = Speaker()
            let permit = speaker.pretence.permit
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            here.forget()
            permit.fallSilent(true)
            await pause(2.5)
            #expect(here.count > 2300)
            await pause(1)
            here.forget()
            await pause(0.5)
            #expect(here.count == 0)
            permit.fallSilent(false)
            #expect(await until(3) { here.count > 200 })
        }

        @Test("Wi-Fi, no cable, no interface, and only listening") func nowhere() async {
            let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
            let watch = network.watch(clocks.follower(), wantsToSend: false)
            defer { watch.stop(); clocks.stop() }
            watch.start {}
            #expect(await until { if case .asking = watch.status { true } else { false } })
            #expect(watch.permit.ticket(for: .sound) == nil && watch.clock.joins == 0)
            #expect(watch.giveClock(true) && watch.permit.ticket(for: .clock)?.isValid == true)
            #expect(await until { watch.clock.joins > 0 })
            let place = NetworkPlace.now(Loopback.interface)
            for (change, problem) in [
                ({ $0.isWiFi = true }, .wiFi), ({ $0.isLinked = false }, .noAddress),
                ({ $0.place = nil }, .noInterface),
            ] as [((inout PretendedNetwork.Content) -> Void, NetworkProblem)] {
                network.change { change(&$0) }
                #expect(await until(7) { watch.status == .nowhere(problem) })
                #expect(watch.permit.ticket(for: .clock) == nil && !watch.answer(sends: true))
                network.change { ($0.isWiFi, $0.isLinked, $0.place) = (false, true, place) }
                #expect(await until(7) { if case .asking = watch.status { true } else { false } })
            }
            watch.stop()
            #expect(watch.permit.ticket(for: .clock) == nil && watch.clock.status == .searching)
        }

        /// As it was measured once: the cable is in, but the system takes the address away for a moment.
        @Test("The address goes and comes back: it goes on at once, without listening again")
        func addressGoes() async {
            let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
            let watch = network.watch(clocks.follower())
            // Longer than usual in these tests, so that it would show.
            let speaker = Speaker(listenFor: 3) { $0.permit = watch.permit }
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); watch.stop(); clocks.stop(); here.stop() }
            watch.start {}
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { watch.answer(sends: true) })
            #expect(await until(7) { speaker.state() == .sending && here.count > 200 })
            #expect(watch.withoutAddressSince == nil)
            let place = NetworkPlace.now(Loopback.interface)!
            let gone = HostClock.now
            network.change { $0.place = NetworkPlace(interface: place.interface, address: nil) }
            speaker.pretence.unplugCable()
            #expect(await until(1) {
                watch.status == .recognising && speaker.state() == .problem(.noAddress)
            })
            await pause(2.6)
            // From when it began, however often somebody has looked since.
            #expect(abs((watch.withoutAddressSince ?? 0) - gone) < FrameTime.second)
            here.forget()
            network.change { $0.place = place }
            speaker.pretence.plugIn()
            let back = HostClock.now
            #expect(await until(1.5) { here.count > 100 })
            #expect((here.all.first?.arrival ?? .max) - back < FrameTime.second)
            #expect(await until(1) { if case .allowed = watch.status { true } else { false } })
            #expect(watch.withoutAddressSince == nil)
            // No cable is something else.
            let bare = NetworkPlace(interface: place.interface, address: nil)
            network.change { ($0.place, $0.isLinked) = (bare, false) }
            #expect(await until(1) { watch.status == .nowhere(.noAddress) })
            #expect(watch.withoutAddressSince == nil)
        }

        /// Asking the system about the network can take long. That must not cost a single packet.
        @Test("The system does not answer: everything goes on, for as long as it takes")
        func systemHangs() async {
            let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
            let watch = network.watch(clocks.follower())
            let speaker = Speaker { $0.permit = watch.permit }
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); watch.stop(); clocks.stop(); here.stop() }
            watch.start {}
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { watch.answer(sends: true) })
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            network.change { $0.hangsFor = 8 }
            await pause(0.5)
            here.forget()
            await pause(10)
            #expect(here.count > 9900 && speaker.state() == .sending)
            let all = here.all.compactMap(\.packet)
            #expect(zip(all, all.dropFirst()).allSatisfy { $1.sequenceNumber == $0.sequenceNumber &+ 1 })
            network.change { $0.hangsFor = 0 }
        }

        /// Then nobody knows where we are, and the address says that it is not where we were. It must not
        /// begin again either when the same address is back: that says nothing about the network.
        @Test("The system does not answer, and the address changes: it ends after three seconds at most")
        func systemHangsElsewhere() async {
            let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
            let watch = network.watch(clocks.follower())
            // The sender itself does not notice anything here. Only the permit can stop it.
            let speaker = Speaker { $0.permit = watch.permit }
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); watch.stop(); clocks.stop(); here.stop() }
            watch.start {}
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { watch.answer(sends: true) })
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            network.change { $0.hangsFor = 12 }
            await pause(1)
            let place = NetworkPlace.now(Loopback.interface)!
            network.change { $0.place = NetworkPlace(interface: place.interface, address: nil) }
            await pause(0.6)
            network.change { $0.place = place }
            await pause(2.9)
            here.forget()
            await pause(4)
            #expect(here.count == 0)
            network.change { $0.hangsFor = 0 }
        }

        /// Another program has them and does not share them, for example the driver of a console. That is a
        /// pity for the clock, but nothing else depends on it.
        @Test("The ports of the clock are taken: sending and receiving work all the same")
        func portsTaken() async {
            let (network, clocks, audio) = (PretendedNetwork(), LoopbackClocks([]), Loopback.freePort())
            let holders = clocks.ports.map { port in
                let holder = socket(AF_INET, SOCK_DGRAM, 0)
                var place = Loopback.socketAddress(INADDR_ANY, port)
                #expect(withUnsafePointer(to: &place) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                })
                return holder
            }
            let watch = network.watch(clocks.follower())
            let speaker = Speaker { ($0.permit, $0.clock) = (watch.permit, watch.clock) }
            let sink = RecordingSink()
            let receiver = StreamReceiver(
                interface: Loopback.interface, streams: [WantedStream(0, one, audio, channels: 2)],
                sink: sink)
            defer {
                holders.forEach { close($0) }
                receiver.stop(); speaker.sender.stop(); watch.stop(); clocks.stop()
            }
            receiver.start()
            watch.start {}
            speaker.sender.begin(.test(one, audio), from: TestSource(constant: 0.4))
            #expect(await until { watch.answer(sends: true) })
            #expect(await until { speaker.state() == .sending && watch.clock.status == .problem(.portTaken) })
            #expect(await until { receiver.status[0]?.stream.state == .playing })
            #expect(speaker.sender.status[7]?.pace == .own)
        }

        /// The computer has much to do. How long is the watch silent?
        @Test("The watch speaks often enough") func watchIsOnTime() async {
            let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
            let watch = network.watch(clocks.follower())
            defer { watch.stop(); clocks.stop() }
            watch.start {}
            await pause(1)
            _ = watch.permit.takeLongestPause()
            await pause(10)
            let longest = Double(watch.permit.takeLongestPause()) / 1e6
            print("The watch was silent for \(longest.text(0)) ms at most, and may be for 3000")
            #expect(longest < 1500)
        }
    }
}
