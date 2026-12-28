// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireTestSupport
@testable import TonewireCore

/// SPEC section 7: the messages of a network clock, and which clock counts if there are several.
@Suite struct PTPTests {
    private let edge = EdgeMemory()
    private func read(_ bytes: [UInt8]) -> PTPMessage? { edge.with(bytes) { PTPMessage($0) } }
    private let time: Int64 = 1_798_761_600_123_456_789

    // MARK: Reading

    /// Written down by hand, so that our own writer cannot hide a mistake.
    @Test func readsASync() throws {
        let bytes: [UInt8] = [
            0x00, 0x02, 0x00, 0x2C, 0x05, 0x00, 0x00, 0x00,  // Sync, version 2, 44 bytes, domain 5, one step
            0x00, 0x00, 0x00, 0x00, 0x00, 0x03, 0x80, 0x00,  // 3.5 ns of correction
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x5E, 0x00, 0x53, 0x01, 0x00, 0x00, 0x00, 0x07,  // port 7
            0x12, 0x34, 0x00, 0xFD,  // sequence number, control, eight per second
            0x00, 0x01, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x09,  // 2^32 + 2 seconds and 9 ns
        ]
        let message = try #require(read(bytes))
        #expect(message.domain == 5 && message.sequence == 0x1234 && message.correction == 3)
        #expect(message.sender == PTPMessage.Sender(clock: 0x0000_5E00_5301_0000, port: 7))
        #expect(message.interval == 125_000_000)
        #expect(message.content == .sync(sent: 4_294_967_298_000_000_009))
        // The same from a clock with two steps, which says only later when it was.
        var two = bytes
        two[6] = 0x02
        #expect(read(two)?.content == .sync(sent: nil))
        // Below zero is allowed for a correction.
        var early = bytes
        early.replaceSubrange(8..<16, with: [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFE, 0x00, 0x00])
        #expect(read(early)?.correction == -2)
    }

    @Test func readsAnAnnounce() throws {
        let bytes: [UInt8] = [
            0x0B, 0x02, 0x00, 0x40, 0x00, 0x00, 0x00, 0x0C, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0x00, 0x00, 0x5E, 0x00, 0x53, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x05, 0x05, 0x01,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00, 0x25, 0x00,
            0x7F, 0x06, 0x21, 0x4E, 0x5D, 0x81,
            0x00, 0x00, 0x5E, 0x00, 0x53, 0x01, 0x00, 0x00, 0x00, 0x03, 0x20,
        ]
        let grandmaster = Grandmaster(
            priority1: 127, clockClass: 6, accuracy: 0x21, variance: 0x4E5D, priority2: 129,
            identity: 0x0000_5E00_5301_0000, stepsRemoved: 3, utcOffset: 37, utcOffsetIsValid: true,
            countsSince1970: true)
        let message = try #require(read(bytes))
        #expect(message.content == .announce(grandmaster) && message.interval == 2 * FrameTime.second)
        #expect(message.sender.clock == 0x0000_5E00_5302_0000)
        var ours = TestClock()
        ours.grandmaster = grandmaster
        ours.sender.clock = 0x0000_5E00_5302_0000
        #expect(read(ours.announce(5))?.content == message.content)
        #expect(PTPClock(identity: grandmaster.identity, domain: 0)?.name
            == "ptp=IEEE1588-2008:00-00-5E-00-53-01-00-00:0")
        #expect(PTPClock(identity: 0x0000_5E00_53AF_0001, domain: 127)?.name
            == "ptp=IEEE1588-2008:00-00-5E-00-53-AF-00-01:127")
        #expect(PTPClock(identity: TestClock.identity, domain: 128) == nil)
        // What a description says can be read again, and is the same clock.
        let ourName = try #require(PTPClock(identity: TestClock.identity, domain: 9))
        #expect(PTPClock(announced: ourName.name) == ourName)
    }

    @Test("Section 10: too short, another version, another kind, nonsense") func leavesOutEverythingElse() {
        let clock = TestClock()
        let good = [clock.sync(1, sent: time), clock.followUp(1, sent: time), clock.announce(1)]
        for bytes in good {
            #expect(read(bytes) != nil)
            // Padding does no harm, but not a single byte may be missing.
            #expect(read(bytes + [1, 2, 3]) == read(bytes))
            for count in 0..<bytes.count { #expect(read(Array(bytes[..<count])) == nil) }
            var one = bytes
            // Version 1 has its number in the second byte too, and 3 does not exist yet.
            for version in [0, 1, 3, 0x11] as [UInt8] {
                one[1] = version
                #expect(read(one) == nil)
            }
            // Version 2.1, and another profile.
            one[1] = 0x12
            one[0] |= 0x10
            #expect(read(one) != nil)
            // It says that it is longer than it is, or too short for what it is.
            for length in [0, 43, UInt8(bytes.count) + 1] {
                one = bytes
                one[3] = length
                #expect(read(one) == nil)
            }
            // A clock that only stands by.
            one = bytes
            one[6] |= 1
            #expect(read(one) == nil)
            // The number for a correction that does not fit.
            one = bytes
            one.replaceSubrange(8..<16, with: [0x7F] + Array(repeating: 0xFF, count: 7))
            #expect(read(one) == nil)
            // Questions and answers between other devices.
            for kind in [1, 2, 3, 4, 7, 9, 10, 12, 13, 15] as [UInt8] {
                one = bytes
                one[0] = kind
                #expect(read(one) == nil)
            }
        }
        // More than a second in the nanoseconds, and a year that nobody lives to see.
        for (place, value) in [(40, 0x3B), (40, 0xFF), (34, 0x01), (35, 0x03)] as [(Int, UInt8)] {
            for bytes in good[..<2] {
                var one = bytes
                one[place] = value
                #expect((read(one) == nil) == (place != 40 || value == 0xFF), "\(place) \(value)")
            }
        }
        // Of a clock with two steps, the time in the Sync does not count.
        var two = clock
        two.isTwoStep = true
        var sync = two.sync(1, sent: time)
        sync[40] = 0xFF
        #expect(read(sync)?.content == .sync(sent: nil))
        // Nobody has these names, and nobody is that far away.
        for (identity, steps) in [(0, 0), (.max, 0), (TestClock.identity, 255)] as [(UInt64, UInt16)] {
            var bad = clock
            bad.grandmaster.identity = identity
            bad.grandmaster.stepsRemoved = steps
            #expect(read(bad.announce(1)) == nil)
        }
        // An interval that cannot be meant seriously.
        for power in [-8, 5, 127, -128] as [Int8] {
            var odd = clock
            odd.syncPower = power
            #expect(read(odd.sync(1, sent: time))?.interval == nil)
        }
    }

    /// Whatever comes, nobody reads too far, and no number overflows.
    @Test("Section 10: random packets") func randomPackets() {
        var random = SeededRandom(1588)
        var listener = PTPListener()
        let clock = TestClock()
        var known = 0
        for i in 0..<200_000 {
            let good = [
                clock.sync(UInt16(i % 9), sent: time), clock.followUp(3, sent: time), clock.announce(1),
            ]
            var bytes = good[i % 3]
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                let place = Int.random(in: 0..<bytes.count, using: &random)
                bytes[place] = .random(in: 0 ... .max, using: &random)
            }
            if Int.random(in: 0..<8, using: &random) == 0 {
                bytes.removeLast(Int.random(in: 0...bytes.count, using: &random))
            }
            let arrival = Int64(i) * FrameTime.millisecond
            edge.with(bytes) { raw in
                if PTPMessage(raw) != nil { known += 1 }
                listener.take(raw, arrival: arrival)
            }
            if i % 50 == 0 { _ = listener.followed(at: arrival) }
        }
        #expect(known > 50_000)
    }

    // MARK: Which clock counts

    /// Several clocks on one network, in artificial time, one millisecond after the other.
    private final class Network {
        struct Device {
            var clock: TestClock
            /// What it shows when our own clock shows zero.
            var ahead: Int64 = 1_000 * FrameTime.second
            var announces = true
            var syncs = true
        }
        var listener = PTPListener()
        var devices: [Device]
        private(set) var now = 50 * FrameTime.second
        private var sequence: UInt16 = 65_500

        init(_ devices: [Device]) { self.devices = devices }

        func run(_ seconds: Double, then: (Network) -> Void = { _ in }) {
            for _ in 0..<Int(seconds * 1000) {
                now += FrameTime.millisecond
                for (i, device) in devices.enumerated() {
                    let place = now / FrameTime.millisecond + Int64(i * 7)
                    if device.announces, place % 2000 == 0 { give(device.clock.announce(1)) }
                    guard device.syncs, place % 125 == 0 else { continue }
                    sequence &+= 1
                    let sent = now + device.ahead
                    if device.clock.isTwoStep {
                        // Sometimes the second half comes first.
                        let halves = [
                            device.clock.sync(sequence, sent: sent, correction: 300),
                            device.clock.followUp(sequence, sent: sent - 1000, correction: 700),
                        ]
                        for half in sequence % 3 == 0 ? halves.reversed() : halves { give(half) }
                    } else {
                        give(device.clock.sync(sequence, sent: sent - 500, correction: 500))
                    }
                }
                if now % (50 * FrameTime.millisecond) == 0 { then(self) }
            }
        }

        private func give(_ bytes: [UInt8]) { bytes.withUnsafeBytes { listener.take($0, arrival: now) } }

        /// The number of the device it follows, by its time. `nil`: none.
        var followed: Int? {
            guard let followed = listener.followed(at: now) else { return nil }
            return devices.firstIndex { device in
                let (frame, since) = FrameTime.frame(at: now + device.ahead)
                return abs(followed.clock.time(of: frame) + since - Double(now)) < 100_000
                    && followed.name == PTPClock(identity: device.clock.grandmaster.identity, domain: 0)
            }
        }
    }

    private func device(
        _ number: UInt64, ahead: Int64, _ change: (inout TestClock) -> Void = { _ in }
    ) -> Network.Device {
        var clock = TestClock(identity: TestClock.identity + number)
        change(&clock)
        return Network.Device(clock: clock, ahead: ahead * FrameTime.second)
    }

    @Test("One step and two steps, with a correction, the halves in any order", arguments: [false, true])
    func oneStepAndTwoSteps(isTwoStep: Bool) {
        let network = Network([device(1, ahead: 1_798_761_600) { $0.isTwoStep = isTwoStep }])
        #expect(network.followed == nil)
        network.run(4)
        #expect(network.followed == 0)
        var wrong = 0
        network.run(20) { if $0.followed != 0 { wrong += 1 } }
        #expect(wrong == 0)
    }

    /// Every rule of the comparison decides once, against all that come after it.
    @Test("The better clock counts, in the order of the standard, not the last one")
    func theBetterClockCounts() {
        let rules: [(inout Grandmaster, UInt8) -> Void] = [
            { $0.priority1 = $1 }, { $0.clockClass = $1 }, { $0.accuracy = $1 }, { $0.variance = UInt16($1) },
            { $0.priority2 = $1 }, { $0.identity = TestClock.identity + UInt64($1) },
            { $0.stepsRemoved = UInt16($1) },
        ]
        for i in rules.indices {
            var (good, bad) = (TestClock().grandmaster, TestClock().grandmaster)
            rules[i](&good, 1)
            rules[i](&bad, 2)
            for later in rules[(i + 1)...] {
                later(&good, 200)
                later(&bad, 1)
            }
            #expect(good.isBetter(than: bad) && !bad.isBetter(than: good), "\(i)")
            #expect(!good.isBetter(than: good))
        }
        for order in [[0, 1, 2], [2, 1, 0], [1, 2, 0]] {
            let all = [
                device(1, ahead: 1000), device(2, ahead: 2000) { $0.grandmaster.priority1 = 100 },
                device(3, ahead: 3000) { $0.grandmaster.clockClass = 6 },
            ]
            let network = Network(order.map { all[$0] })
            network.run(6)
            #expect(network.followed == order.firstIndex(of: 1))
        }
    }

    @Test("Three announcements are missing: the next one, and back again") func theNextOneTakesOver() {
        let network = Network([
            device(1, ahead: 1000) { $0.grandmaster.priority1 = 1 }, device(2, ahead: 2000),
        ])
        network.run(5)
        #expect(network.followed == 0)
        // It still sends its time, but does not announce itself any more. Two of them may be missing.
        network.devices[0].announces = false
        network.run(4)
        #expect(network.followed == 0)
        network.run(4)
        #expect(network.followed == 1)
        // One single announcement from it does not move anything, the second one does.
        network.devices[0].announces = true
        network.run(2)
        #expect(network.followed == 1)
        network.run(2.1)
        #expect(network.followed == 0)
        // Its time stops, although it goes on announcing itself.
        network.devices[0].syncs = false
        network.run(1.5)
        #expect(network.followed == 0)
        network.run(1)
        #expect(network.followed == 1)
        network.devices[1].syncs = false
        network.run(3)
        #expect(network.followed == nil)
    }

    /// It announces itself twice per second, so its announcements are missed before its time is too old. Then
    /// it comes back with another time. The old one must not count again, not even for a moment.
    @Test("Gone, and back with another time", arguments: 0..<4) func backWithAnotherTime(phase: Int) {
        var clock = TestClock(identity: TestClock.identity + 1)
        clock.announcePower = -1
        var listener = PTPListener()
        var (now, tick, ahead, isOn) = (50 * FrameTime.second, 0, 1_000 * FrameTime.second, true)
        /// One millisecond. Is there a clock, and is it the right one?
        func step() -> (isValid: Bool, isRight: Bool) {
            now += FrameTime.millisecond
            if now % (125 * FrameTime.millisecond) == 0 {
                tick += 1
                let messages = tick % 4 == 0 ? [clock.announce(1)] : []
                for bytes in messages + [clock.sync(1, sent: now + ahead)] where isOn {
                    bytes.withUnsafeBytes { listener.take($0, arrival: now) }
                }
            }
            guard let followed = listener.followed(at: now), now <= followed.isValidUntil
            else { return (false, false) }
            let (frame, since) = FrameTime.frame(at: now + ahead)
            return (true, abs(followed.clock.time(of: frame) + since - Double(now)) < 100_000)
        }
        while tick < 80 + phase { _ = step() }
        #expect(step() == (true, true))
        isOn = false
        var gone = 0
        while step().isValid { gone += 1 }
        #expect((1300...2100).contains(gone), "\(gone)")
        (isOn, ahead) = (true, 77 * FrameTime.second)
        var (wrong, right) = (0, 0)
        for _ in 0..<3000 {
            let now = step()
            if now.isValid { if now.isRight { right += 1 } else { wrong += 1 } }
        }
        #expect(wrong == 0 && right > 1800, "\(wrong) \(right)")
    }

    @Test("Another domain, no announcement, and rubbish next to it") func onlyWhatBelongsToIt() {
        let network = Network([
            device(1, ahead: 1000) { $0.domain = 3; $0.grandmaster.priority1 = 1 },
            device(2, ahead: 2000) { $0.version = 1; $0.grandmaster.priority1 = 1 },
            device(3, ahead: 3000) { $0.grandmaster.priority1 = 1 }, device(4, ahead: 4000),
        ])
        network.devices[2].announces = false
        network.run(6)
        #expect(network.followed == 3)
        // Somebody floods the network with names, each of them better than ours. None of them has a time.
        for i in 0..<5000 {
            var clock = TestClock(identity: TestClock.identity + 5000 + UInt64(i))
            clock.grandmaster.priority1 = 0
            for _ in 0..<2 {
                clock.announce(1).withUnsafeBytes { network.listener.take($0, arrival: network.now) }
            }
        }
        #expect(network.followed == 3)
        network.run(5)
        #expect(network.followed == 3)
    }

    /// The same clock from two ports of a switch, for example.
    @Test func theShorterWay() {
        func port(_ sender: UInt64, _ steps: UInt16, ahead: Int64) -> Network.Device {
            var one = device(1, ahead: ahead)
            one.clock.sender.clock = TestClock.identity + sender
            one.clock.grandmaster.stepsRemoved = steps
            return one
        }
        let network = Network([port(5, 2, ahead: 1000), port(6, 1, ahead: 2000)])
        network.run(5)
        #expect(network.followed == 1)
        let equal = Network([port(6, 1, ahead: 1000), port(5, 1, ahead: 2000)])
        equal.run(5)
        #expect(equal.followed == 1)
    }
}
