// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 7: what a leader writes, the time it gives, and when it may lead at all. In artificial time.
@Suite struct PTPLeadingTests {
    private let identity = TestClock.identity
    private let time: Int64 = 1_798_761_600_123_456_789
    private func read(_ bytes: [UInt8]) -> PTPMessage? { bytes.withUnsafeBytes { PTPMessage($0) } }
    private func question(_ bytes: [UInt8]) -> PTPWriter.Question? {
        bytes.withUnsafeBytes { PTPWriter.Question($0) }
    }

    // MARK: Writing

    /// Written down by hand, so that our own reader cannot hide a mistake.
    @Test func everyByte() {
        let writer = PTPWriter(identity: identity, domain: 5)
        let sender: [UInt8] = [0x00, 0x00, 0x5E, 0x00, 0x53, 0x01, 0x00, 0x00, 0x00, 0x01]
        let nothing = [UInt8](repeating: 0, count: 12)
        // 1 798 761 600 s and 123 456 789 ns.
        let stamp: [UInt8] = [0x00, 0x00, 0x6B, 0x36, 0xEC, 0x80, 0x07, 0x5B, 0xCD, 0x15]
        let sync: [UInt8] = [0x00, 0x02, 0x00, 0x2C, 0x05, 0x00, 0x02, 0x00] + nothing + sender
            + [0x12, 0x34, 0x00, 0xFD] + stamp
        #expect(writer.sync(0x1234, at: time) == sync)
        let followUp: [UInt8] = [0x08, 0x02, 0x00, 0x2C, 0x05, 0x00, 0x00, 0x00] + nothing + sender
            + [0x12, 0x34, 0x02, 0xFD] + stamp
        #expect(writer.followUp(0x1234, sent: time) == followUp)
        let announce: [UInt8] = [0x0B, 0x02, 0x00, 0x40, 0x05, 0x00, 0x00, 0x00] + nothing + sender
            + [0x00, 0x07, 0x05, 0x01] + [UInt8](repeating: 0, count: 10)
            + [0x00, 0x25, 0x00, 0xFE, 0xF8, 0xFE, 0xFF, 0xFF, 0xFE] + sender[..<8] + [0x00, 0x00, 0xA0]
        #expect(writer.announce(7) == announce)
        // Before the beginning of all times there is nothing.
        #expect(writer.sync(1, at: -5).suffix(10) == [UInt8](repeating: 0, count: 10))
    }

    @Test func canBeRead() {
        let writer = PTPWriter(identity: identity, domain: 0)
        #expect(read(writer.sync(1, at: time))?.content == .sync(sent: nil))
        #expect(read(writer.sync(1, at: time))?.interval == PTPWriter.syncInterval)
        #expect(read(writer.followUp(1, sent: time))?.content == .followUp(sent: time))
        let announce = read(writer.announce(1))
        #expect(announce?.content == .announce(PTPWriter.grandmaster(identity)))
        #expect(announce?.interval == PTPWriter.announceInterval && announce?.sender == writer.sender)
    }

    /// How a device asks for the way through the network, and what it gets back.
    @Test func answersQuestions() throws {
        let writer = PTPWriter(identity: identity, domain: 0)
        let asked: [UInt8] = [0x01, 0x02, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0, 0, 0, 0, 0, 5, 0x80, 0]
            + [0, 0, 0, 0, 0x00, 0x00, 0x5E, 0x00, 0x53, 0x09, 0x00, 0x00, 0x00, 0x03]
            + [0xAB, 0xCD, 0x01, 0x7F] + [UInt8](repeating: 0, count: 10)
        // Another name than the function: Swift 6.2 does not find that otherwise.
        let first = try #require(question(asked))
        #expect(first.sequence == 0xABCD && first.domain == 0)
        #expect(first.sender == PTPMessage.Sender(clock: identity + 0x8_0000, port: 3))
        let answer = writer.answer(to: first, received: time)
        // Its number, its correction and its name go back unchanged.
        #expect(answer.count == 54 && answer[..<4] == [0x09, 0x02, 0x00, 0x36] && answer[32] == 3)
        #expect(answer[8..<16] == asked[8..<16] && answer[30..<32] == [0xAB, 0xCD])
        #expect(answer[34..<44] == writer.followUp(1, sent: time)[34...] && answer[44...] == asked[20..<30])
        // Nobody else takes it for the time itself.
        #expect(read(answer) == nil && read(asked) == nil)
        for count in 0..<asked.count { #expect(self.question(Array(asked[..<count])) == nil) }
        for (place, value) in [(0, 0), (0, 9), (1, 1), (3, 43), (3, 45)] as [(Int, UInt8)] {
            var one = asked
            one[place] = value
            #expect(self.question(one) == nil, "\(place)")
        }
    }

    @Test("Every clock that is meant to lead is better") func theLastOfAll() {
        let ours = PTPWriter.grandmaster(1)
        for priority in 0...253 as ClosedRange<UInt8> {
            let device = Grandmaster(priority1: priority, clockClass: 255, identity: identity)
            #expect(device.isBetter(than: ours))
        }
        #expect(ours.priority1 < 255 && ours.isBetter(than: PTPWriter.grandmaster(2)))
    }

    // MARK: The time

    @Test("The time never jumps, whatever its source says") func neverJumps() {
        var time = LeaderTime(at: 1000, showing: self.time)
        #expect(time.time(at: 1000) == self.time && time.time(at: 2000) == self.time + 1000)
        var random = SeededRandom(7)
        var (host, last, speed) = (Int64(1000), self.time, 0.0)
        for i in 0..<100_000 {
            let aim = [40e-6, -40e-6, 0.9, -1, .nan, .infinity, 0][i / 1000 % 7]
            let step = Int64.random(in: 1...200_000_000, using: &random)
            host += step
            let before = time.time(at: host)
            time.advance(to: host, aim: aim)
            let now = time.time(at: host)
            // Reading it before or after makes no difference, and it runs at most half a thousandth wrong.
            #expect(abs(now - before) <= 1 && abs(Double(now - last - step)) <= Double(step) * 501e-6 + 1)
            #expect(abs(time.speed - speed) <= 0.2e-6 * Double(step) / 1e9 + 1e-15)
            (last, speed) = (now, time.speed)
        }
        #expect(abs(time.speed) <= LeaderTime.speedLimit)
        // Backwards does nothing.
        time.advance(to: host - 5, aim: 0)
        #expect(time.time(at: host) == last)
        time.skip(1000)
        #expect(time.time(at: host) == last + 1000)
    }

    /// Three days with the speed of a sound card. What does not fit into whole nanoseconds must not get lost.
    @Test func staysExact() {
        var time = LeaderTime(at: 0, showing: 0)
        var host: Int64 = 0
        for _ in 0..<60 * 8 {
            host += FrameTime.second / 8
            time.advance(to: host, aim: 9.3e-6)
        }
        let (from, begin) = (host, time.time(at: host))
        #expect(abs(time.speed - 9.3e-6) < 1e-12)
        for _ in 0..<3 * 86_400 * 8 {
            host += FrameTime.second / 8
            time.advance(to: host, aim: 9.3e-6)
        }
        let expected = Double(host - from) * 9.3e-6
        #expect(abs(Double(time.time(at: host) - begin - (host - from)) - expected) < 20)
    }

    /// Whoever follows stays with it, also while the speed changes from one clock to another.
    @Test("Followers stay with it when the pace changes") func followersStay() {
        var time = LeaderTime(at: 0, showing: self.time)
        var follower = SyncEstimator()
        var random = SeededRandom(12)
        var (most, lost) = (0.0, 0)
        for i in 1...8 * 1200 {
            let host = Int64(i) * FrameTime.second / 8
            // After five minutes it follows a sound card that is quite wrong, and later the computer again.
            time.advance(to: host, aim: (2400..<6400).contains(i) ? 45e-6 : 0)
            let way = Int64.random(in: 20_000...120_000, using: &random)
            if !follower.take(time.time(at: host), arrival: host + way), i > 80 { lost += 1 }
            guard i > 80, let clock = follower.clock else { continue }
            let (frame, since) = FrameTime.frame(at: time.time(at: host))
            most = max(most, abs(clock.time(of: frame) + since - Double(host)) / 1e6)
        }
        #expect(most < 0.5 && lost == 0, "\(most) ms, \(lost) lost")
    }

    /// Another clock has led until now and stops. Nobody must notice.
    @Test("Goes on where another clock has stopped",
          arguments: [0, 20_000, 86_400 * 9, 1_798_761_600] as [Int64])
    func goesOn(beginning: Int64) throws {
        // Also shortly before the numbers of the frames begin again.
        for extra in [0, 89_478 - beginning % 89_478] as [Int64] {
            let start = (beginning + extra) * FrameTime.second + 123_456_789
            var estimator = SyncEstimator()
            var arrival: Int64 = 0
            func other(_ host: Int64) -> Int64 { start + host + Int64(Double(host) * 25e-6) }
            for i in 0...480 {
                arrival = Int64(i) * FrameTime.second / 8
                _ = estimator.take(other(arrival), arrival: arrival + 50_000)
            }
            let clock = try #require(estimator.clock)
            let now = arrival + 13 * FrameTime.second
            // The last message was very late.
            for late in [50_000, 90_000_000] as [Int64] {
                var ours = try #require(
                    LeaderTime(continuing: clock, near: other(arrival), at: arrival + late, now: now))
                // It is late by the way that the fastest message took.
                func off(_ host: Int64) -> Int64 { ours.time(at: host) - other(host) + 50_000 }
                #expect(abs(off(now)) < 5000, "\(off(now))")
                #expect(abs(ours.speed - 25e-6) < 1e-6)
                let later = now + FrameTime.second
                ours.advance(to: later, aim: 0)
                #expect(abs(off(later)) < 5000)
            }
            let wrong = other(arrival) + FrameTime.second
            #expect(LeaderTime(continuing: clock, near: wrong, at: arrival, now: now) == nil)
            let tooLate = 8 * 3600 * FrameTime.second
            #expect(LeaderTime(continuing: clock, near: start, at: 0, now: tooLate) == nil)
        }
    }

    // MARK: Who may lead

    /// Several computers that would lead, and devices that do. A message takes one step of ten milliseconds.
    private struct Network {
        struct Device {
            var clock: TestClock
            var isOn = true
            /// Like a real one, it is silent when it hears a better one.
            var givesWay = false
        }
        static let step = 10 * FrameTime.millisecond
        var elections: [ClockElection] = []
        var devices: [Device] = []
        private(set) var now: Int64 = 1000 * FrameTime.second
        private var underway: [[UInt8]] = []
        private var nextAnnounce: [Int64] = []
        private var sequence: UInt16 = 0
        /// How often two gave the time in the same step.
        private(set) var doubles = 0
        /// How often it changed who gives the time.
        private(set) var changes = 0
        private var last: Set<UInt64> = []

        mutating func add(_ number: UInt64, listenFor: Double = 12) {
            elections.append(ClockElection(
                identity: TestClock.identity + number, domain: 0, listenFor: Int64(listenFor * 1e9),
                introduceFor: 3 * FrameTime.second, now: now))
            nextAnnounce.append(0)
        }

        var leaders: [Int] { elections.indices.filter { elections[$0].state == .leading } }

        mutating func run(_ seconds: Double, then: (Network) -> Void = { _ in }) {
            for _ in 0..<Int(seconds * 100) {
                now += Self.step
                sequence &+= 1
                let heard = underway
                underway = []
                var giving: Set<UInt64> = []
                for i in elections.indices {
                    for bytes in heard { bytes.withUnsafeBytes { raw in
                        if let message = PTPMessage(raw) { elections[i].hear(message, at: now) }
                    } }
                    elections[i].look(at: now)
                    let writer = PTPWriter(identity: elections[i].ours.clock, domain: 0)
                    switch elections[i].state {
                    case .listening, .following: nextAnnounce[i] = 0
                    case .introducing, .leading:
                        if now >= nextAnnounce[i] {
                            underway.append(writer.announce(sequence))
                            nextAnnounce[i] = now + PTPWriter.announceInterval
                        }
                    }
                    if elections[i].state == .leading {
                        giving.insert(writer.sender.clock)
                        if sequence % 12 == 0 { underway.append(writer.sync(sequence, at: now)) }
                    }
                }
                for device in devices where device.isOn {
                    let isBeaten = device.givesWay && elections.contains {
                        $0.state == .leading
                            && !device.clock.grandmaster.isBetter(than: PTPWriter.grandmaster($0.ours.clock))
                    }
                    guard !isBeaten else { continue }
                    giving.insert(device.clock.sender.clock)
                    if sequence % 200 == 0 { underway.append(device.clock.announce(sequence)) }
                    if sequence % 12 == 6 { underway.append(device.clock.sync(sequence, sent: now)) }
                }
                if giving.count > 1 { doubles += 1 }
                if giving.count == 1, giving != last { (changes, last) = (changes + 1, giving) }
                then(self)
            }
        }
    }

    @Test("Listens for twelve seconds, says who it is, and only then gives the time") func alone() {
        var network = Network()
        network.add(1)
        network.run(11.9)
        guard case .listening = network.elections[0].state else { return #expect(Bool(false)) }
        network.run(0.2)
        guard case .introducing = network.elections[0].state else { return #expect(Bool(false)) }
        network.run(2.8)
        #expect(network.leaders == [])
        network.run(0.2)
        #expect(network.leaders == [0])
        network.elections[0].startOver(at: network.now)
        network.run(14.9)
        #expect(network.leaders == [])
        network.run(0.2)
        #expect(network.leaders == [0])
    }

    /// Even a clock that would lose by the rules. We are only there in case nobody else is.
    @Test("Is silent for every other clock, also for a worse one", arguments: [1, 128, 255] as [UInt8])
    func givesWay(priority: UInt8) {
        var network = Network()
        network.add(1)
        var clock = TestClock(identity: TestClock.identity + 0x90)
        clock.grandmaster.priority1 = priority
        network.devices = [Network.Device(clock: clock)]
        network.run(60)
        #expect(network.leaders == [] && network.changes == 1 && network.doubles == 0)
        #expect(network.elections[0].other == clock.grandmaster)
        // It is switched off. After twelve seconds of silence, and the introduction, we begin.
        network.devices[0].isOn = false
        network.run(14.5)
        #expect(network.leaders == [])
        network.run(3)
        #expect(network.leaders == [0])
        // It comes back: we stop with the first message from it.
        network.devices[0].isOn = true
        network.run(60)
        #expect(network.leaders == [] && network.changes == 3 && network.doubles <= 15, "\(network.doubles)")
    }

    /// A device of the rules that would be worse than us: it gives way too. Then nobody is left, and it
    /// begins from the beginning, but never back and forth.
    @Test func bothGiveWay() {
        var network = Network()
        network.add(1)
        network.run(20)
        var clock = TestClock(identity: TestClock.identity + 0x90)
        clock.grandmaster.priority1 = 255
        network.devices = [Network.Device(clock: clock, givesWay: true)]
        network.run(600)
        #expect(network.changes <= 3 && network.leaders.count <= 1, "\(network.changes)")
    }

    @Test("Two that begin together: one leads, for good", arguments: [0.0, 0.01, 0.02, 0.05, 0.5, 1.99, 3, 5])
    func twoOfUs(later: Double) {
        for order in [[1, 2], [2, 1]] as [[UInt64]] {
            var network = Network()
            network.add(order[0])
            network.run(later)
            network.add(order[1])
            network.run(600)
            #expect(network.leaders.count == 1 && network.changes == 1 && network.doubles == 0, "\(order)")
            // If both begin in the same moment, the lower name stays, no matter who was first.
            if later == 0 { #expect(network.leaders == [order[0] == 1 ? 0 : 1]) }
        }
    }

    @Test func manyOfUs() {
        var random = SeededRandom(3)
        for _ in 0..<30 {
            var network = Network()
            for i in 0..<6 as Range<UInt64> {
                network.add(i + 1, listenFor: .random(in: 12...14, using: &random))
                network.run(.random(in: 0...0.5, using: &random))
            }
            network.run(120)
            #expect(network.leaders.count == 1 && network.changes == 1 && network.doubles == 0)
            // The one that leads goes. One of the others takes over.
            network.elections.remove(at: network.leaders[0])
            network.run(60)
            #expect(network.leaders.count == 1 && network.changes == 2 && network.doubles == 0)
        }
    }

    /// Two networks become one: both have led for a long time.
    @Test func twoNetworksMeet() {
        var (one, other) = (Network(), Network())
        one.add(1)
        other.add(2)
        one.run(30)
        other.run(30)
        #expect(one.leaders == [0] && other.leaders == [0])
        one.elections += other.elections
        var both = one
        both.add(3)
        both.elections.removeLast()
        both.run(60)
        #expect(both.leaders.count == 1 && both.doubles <= 15, "\(both.doubles)")
        let before = both.changes
        both.run(600)
        #expect(both.leaders.count == 1 && both.changes == before)
    }

    @Test func whatIsNoOtherClock() {
        func leading() -> ClockElection {
            var one = ClockElection(identity: identity, domain: 0, listenFor: 10, introduceFor: 0, now: 0)
            one.look(at: 10)
            one.look(at: 10)
            return one
        }
        func hears(_ messages: [[UInt8]]) -> ClockElection.State {
            var one = leading()
            for bytes in messages { bytes.withUnsafeBytes { one.hear(PTPMessage($0)!, at: 20) } }
            return one.state
        }
        #expect(leading().state == .leading)
        // Our own messages, and those of another domain.
        let ours = PTPWriter(identity: identity, domain: 0)
        #expect(hears([ours.announce(1), ours.sync(1, at: 5), ours.followUp(1, sent: 5)]) == .leading)
        var foreign = TestClock(identity: identity + 7)
        foreign.domain = 3
        #expect(hears([foreign.announce(1), foreign.sync(1, sent: 5)]) == .leading)
        // A switch passes on our own time under its own name.
        foreign.domain = 0
        foreign.grandmaster = PTPWriter.grandmaster(identity)
        foreign.grandmaster.stepsRemoved = 1
        #expect(hears([foreign.announce(1), foreign.sync(1, sent: 5)]) == .leading)
        // The same switch now follows somebody else.
        var better = foreign
        better.grandmaster = Grandmaster(identity: identity + 9)
        #expect(hears([foreign.announce(1), better.announce(2)]) == .following)
        // Somebody gives a time without a name. In doubt that is another clock.
        #expect(hears([foreign.sync(1, sent: 5)]) == .following)
    }

    /// Some clocks announce themselves only every sixteen seconds.
    @Test func aRareAnnouncement() {
        var clock = TestClock(identity: identity + 7)
        clock.announcePower = 4
        var one = ClockElection(
            identity: identity, domain: 0, listenFor: 12 * FrameTime.second, introduceFor: 0, now: 0)
        clock.announce(1).withUnsafeBytes { one.hear(PTPMessage($0)!, at: 0) }
        one.look(at: 50 * FrameTime.second)
        #expect(one.state == .following)
        one.look(at: 56 * FrameTime.second)
        #expect(one.state != .following)
    }
}
