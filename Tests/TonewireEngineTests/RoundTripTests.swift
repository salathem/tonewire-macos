// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Testing
import TonewireAudio
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// From one card through the network to another one, in real time: two or more complete engines, each with a
/// card that does not exist, and real packets and announcements over the loopback interface.
@Suite(.serialized) struct RoundTripTests {
    /// A computer with the app on it.
    private final class Computer {
        let folder = TestFolder()
        let card = PretendedCard()
        let network: LoopbackNetwork
        let clocks: any EngineClocks
        let thread: CardThread
        private(set) var engine: Engine

        /// `group`: it sends to this one and those after it. `nil`: it only listens. `most`: later it may get
        /// so many channels.
        init(
            _ network: LoopbackNetwork, _ name: String, group: Int?, channels: Int, most: Int? = nil,
            clocks: any EngineClocks = NoClocks(), playing sound: CardThread.Sound? = nil,
            expecting: @escaping @Sendable (Int) -> Float = { Float(CardThread.value($0)) }
        ) throws {
            var setup = Setup.test(
                name: name, channels: channels, group: LoopbackNetwork.group(group ?? 200),
                port: network.port,
                id: UInt64(group ?? 99) << 32)
            setup.sends = group != nil
            try folder.store.save(setup)
            card.change { $0.driver = CardState.Driver(name: name, channels: channels) }
            thread = CardThread(card, channels: most ?? channels, playing: sound, expecting: expecting)
            engine = Engine(folder.store, network.parts(card, clocks))
            (self.network, self.clocks) = (network, clocks)
            engine.start()
        }

        func change(channels: Int) throws {
            var setup = engine.setup!
            setup.channels = channels
            try engine.change(to: setup)
        }

        func stop() { engine.stop() }

        /// Like after a restart of the computer: everything it knows is in its files.
        func startAgain() {
            engine = Engine(folder.store, network.parts(card, clocks))
            engine.start()
        }

        func end() {
            engine.stop()
            thread.stop()
        }

        /// Chooses these from the list, as somebody would by clicking.
        func choose(_ names: [String]) throws {
            for name in names {
                try #require(
                    until { engine.choices.contains { $0.entry.stream.name == name } }, "\(name) is not there"
                )
                try engine.add(engine.choices.first { $0.entry.stream.name == name }!)
            }
        }

        var states: [IncomingState] { engine.report.incoming.map(\.state) }
    }

    @Test("Every channel of one card ends up in its place on the other one",
        arguments: hasThreadSanitizer ? [2] : [2, 8, 16, 64])
    func everyChannel(_ channels: Int) throws {
        let network = LoopbackNetwork()
        network.startClock()
        // It sends something too, and never sees that in its own list.
        let listener = try Computer(network, "Here", group: 100, channels: channels) { _, _ in 0.9 }
        let talker = try Computer(network, "There", group: 1, channels: channels)
        defer {
            [listener, talker].forEach { $0.end() }
            network.close()
        }
        let names = talker.engine.setup!.streams(lastVersion: 0).map(\.name)
        #expect(names.count == max(1, channels / 8))
        try listener.choose(names)
        #expect(until { listener.states == names.map { _ in .playing } }, "\(listener.states)")
        #expect(!listener.engine.choices.contains { $0.entry.stream.name.hasPrefix("Here") })
        // It may take a moment until all of them have found their places.
        #expect(until { listener.thread.isRight(for: 0.1) }, "\(listener.thread.inputs(channels))")
        usleep(500_000)
        #expect(listener.thread.isRight(for: 3), "\(listener.thread.inputs(channels))")
        #expect(until(15) { listener.engine.report.light == .green } && talker.engine.report.light == .green)
        let levels = listener.engine.takeIncomingLevels()
        #expect(levels.count == names.count)
        let reports = listener.engine.report.incoming
        #expect(reports.allSatisfy { $0.lost == 0 && hasReserve($0) }, "\(reports)")
        guard channels == 2 else { return }
        // It was off, and the sound had to stop. When it is back, that is no longer held against it.
        talker.stop()
        #expect(until { listener.states == [.missing] })
        #expect(listener.engine.report.incoming[0].leastReserve == nil)
        talker.startAgain()
        #expect(until { listener.states == [.playing] && listener.thread.isRight(for: 0.1) })
        usleep(600_000)
        #expect(listener.engine.report.incoming[0].leastReserve ?? 0 > 0)
    }

    @Test("The one who listens gets other channels: how long that really takes") func listenerChanges() throws
    {
        let network = LoopbackNetwork()
        network.startClock()
        let listener = try Computer(network, "Here", group: nil, channels: 2, most: 8)
        let talker = try Computer(network, "There", group: 1, channels: 2)
        defer {
            [listener, talker].forEach { $0.end() }
            network.close()
        }
        try listener.choose(["There"])
        let expected = [Float(CardThread.value(0)), Float(CardThread.value(1))]
        #expect(until { zip(listener.thread.inputs(2), expected).allSatisfy { abs($0 - $1) < 1e-4 } })
        try listener.change(channels: 8)
        let began = HostClock.now
        #expect(until { listener.thread.inputs(2) == [0, 0] })
        #expect(until { zip(listener.thread.inputs(2), expected).allSatisfy { abs($0 - $1) < 1e-4 } })
        let seconds = Double(HostClock.now - began) / 1e9
        print("Other channels while it only listens: \(seconds.text(1)) s")
        #expect(seconds > 1 && seconds < 2.5 && Interruption.receiving == .moment)
    }

    @Test("Another program has the ports of the clock for itself alone: what comes in plays all the same")
    func clockPortsTaken() throws {
        let network = LoopbackNetwork()
        let taken = network.takeClockPorts()
        var isTaken = true
        func giveBack() {
            if isTaken { taken.forEach { close($0) } }
            isTaken = false
        }
        let clocks = network.clocks()
        let listener = try Computer(network, "Here", group: nil, channels: 2, clocks: clocks)
        let talker = try Computer(network, "There", group: 1, channels: 2)
        network.startClock()
        defer {
            [listener, talker].forEach { $0.end() }
            giveBack()
            network.close()
        }
        try listener.choose(["There"])
        #expect(until { listener.states == [.playing] && listener.thread.isRight(for: 0.1) })
        usleep(500_000)
        #expect(listener.thread.isRight(for: 3), "\(listener.thread.inputs(2))")
        let report = listener.engine.report
        #expect(report.light == .green && report.incoming[0].lost == 0, "\(report)")
        #expect(clocks.status == ClockStatus() && clocks.lead(at: HostClock.now) == nil)
        // As soon as the ports are free, everybody follows the clock. The one who sends begins anew for that.
        giveBack()
        #expect(until { clocks.status.source == .network && talker.engine.report.light == .green })
        #expect(until { listener.thread.isRight(for: 1) } && listener.engine.report.light == .green)
    }

    @Test("Three devices. The one in the middle goes and comes back, and then begins again somewhere else")
    func middleGoes() throws {
        let network = LoopbackNetwork()
        network.startClock()
        // The first one has 0.1 and 0.2, the next one 0.3 and 0.4, and so on.
        let expected: @Sendable (Int) -> Float = { Float($0 + 1) / 10 }
        let listener = try Computer(network, "Here", group: nil, channels: 8, expecting: expected)
        let talkers = try (0..<3).map { i in
            try Computer(network, "T\(i)", group: 10 * (i + 1), channels: 2) { channel, _ in
                expected(2 * i + channel)
            }
        }
        defer {
            (talkers + [listener]).forEach { $0.end() }
            network.close()
        }
        try listener.choose(["T0", "T1", "T2"])
        func plays(_ who: Set<Int>) -> Bool {
            let inputs = listener.thread.inputs(8)
            return (0..<8).allSatisfy { abs(inputs[$0] - (who.contains($0 / 2) ? expected($0) : 0)) < 1e-4 }
        }
        #expect(until { plays([0, 1, 2]) }, "\(listener.thread.inputs(8))")
        let before = listener.engine.report.incoming

        talkers[1].stop()
        #expect(until { plays([0, 2]) }, "\(listener.thread.inputs(8))")
        #expect(until { listener.states == [.playing, .missing, .playing] }, "\(listener.states)")
        #expect(listener.engine.report.light == .orange(.incoming(name: "T1", .missing)))
        // In between, nothing that sounds like it ever comes back.
        for _ in 0..<50 {
            usleep(10_000)
            #expect(plays([0, 2]))
        }
        talkers[1].startAgain()
        #expect(until { plays([0, 1, 2]) }, "\(listener.thread.inputs(8))")

        // Another address: nobody clicks anywhere, and it lies where it did.
        var setup = talkers[1].engine.setup!
        setup.firstGroup = address(LoopbackNetwork.group(77))
        try talkers[1].engine.change(to: setup)
        #expect(until { plays([0, 2]) })
        #expect(until(20) { plays([0, 1, 2]) }, "\(listener.engine.report.incoming)")
        let after = listener.engine.incoming.streams
        #expect(after[1].group == setup.firstGroup && after.map(\.inputs) == [1...2, 3...4, 5...6])
        // The others have not noticed anything of all that.
        for i in [0, 2] {
            let (old, new) = (before[i], listener.engine.report.incoming[i])
            #expect(old.stream == new.stream && new.lost == old.lost && hasReserve(new), "\(new)")
        }
        // And it is stored: after a restart it is there at once.
        listener.stop()
        listener.startAgain()
        #expect(until { plays([0, 1, 2]) })
    }

    /// Always the same in every channel, like the ones of a `CardThread`.
    private struct Steady: BlockSource {
        func fill(_ block: borrowing OutgoingBlock) -> Bool {
            for channel in 0..<block.channels {
                block.samples(of: channel)?.update(repeating: Float(CardThread.value(channel)))
            }
            return true
        }
    }

    @Test("Somebody changes the channels of the device that sends: 2, 8, 2, 8, 16, and then another format")
    func otherChannels() throws {
        let network = LoopbackNetwork()
        network.startClock()
        let listener = try Computer(network, "Here", group: nil, channels: 16)
        let talker = try Computer(network, "There", group: 1, channels: 2, most: 16)
        let other = try Computer(network, "Other", group: 30, channels: 2) { channel, _ in
            Float(channel + 2) / 9
        }
        let announcements = Listener(0xEFFF_FFFF, network.announcementPort)
        defer {
            [listener, talker, other].forEach { $0.end() }
            network.close()
            announcements.stop()
        }
        try listener.choose(["There", "Other"])
        /// The first stream begins at this input and has so many channels. The other one never moves.
        func plays(_ first: Int, _ channels: Int) -> Bool {
            let inputs = listener.thread.inputs(16)
            return (0..<16).allSatisfy { input in
                let place = input - first + 1
                let expected = (2..<4).contains(input) ? Float(input) / 9
                    : (0..<channels).contains(place) ? Float(CardThread.value(place)) : 0
                return abs(inputs[input] - expected) < 1e-4
            }
        }
        #expect(until { plays(1, 2) }, "\(listener.thread.inputs(16))")
        let before = listener.engine.report.incoming[1]
        let identity = listener.engine.incoming.streams[0].announced?.identity
        listener.thread.forgetSteps()

        for (channels, first) in [(8, 5), (2, 5), (8, 5), (16, 5)] {
            try talker.change(channels: channels)
            // Until it has noticed that the old sound has stopped.
            #expect(until { listener.states != [.playing, .playing] })
            #expect(
                until(25) { plays(first, min(8, channels)) }, "\(channels): \(listener.thread.inputs(16))")
            #expect(until { listener.states == [.playing, .playing] }, "\(listener.states)")
            // The same number, whatever else has changed.
            #expect(listener.engine.incoming.streams[1].announced?.identity == identity)
        }
        #expect(until { listener.engine.incoming.streams.map(\.name) == ["Other", "There 1–8"] })
        // The second stream of the device is in the list. The card has only four more inputs.
        #expect(until { listener.engine.choices.map(\.entry.stream.name).contains("There 9–16") })
        let second = listener.engine.choices.first { $0.entry.stream.name == "There 9–16" }
        #expect(second?.state == .refused(.noInputs(free: 4)))
        #expect(second?.entry.identity?.session == identity.map { $0.session + 1 })

        // The same device sends 16 bits instead of 24 from now on.
        talker.stop()
        #expect(until { plays(5, 0) })
        let outlet = network.open("")
        defer { outlet.stop() }
        let stream = try #require(
            OwnStream(
                id: talker.engine.setup!.id, name: "There 1–8", group: LoopbackNetwork.group(1),
                port: network.port,
                reserved: nil, format: .l16, channels: 8))
        #expect(outlet.begin(stream, from: Steady()))
        #expect(until(25) { plays(5, 8) }, "\(listener.states) \(listener.thread.inputs(16))")
        #expect(until { listener.states == [.playing, .playing] })
        #expect(listener.engine.incoming.streams[1].format == .l16)

        // The other one has not noticed anything, and there was never a click or anything that was read
        // wrongly: the quickest thing was a fade within a millisecond.
        let after = listener.engine.report.incoming[0]
        #expect(after.stream == before.stream && after.lost == before.lost && hasReserve(after))
        let loudest = Float(3) / 9
        #expect(listener.thread.largestStep <= loudest * 1.6 / 47, "\(listener.thread.largestStep)")
        #expect(listener.thread.loudest <= loudest + 1e-4)
    }

    // MARK: - The delay

    /// High and low, 100 ms each.
    private static let clicks: CardThread.Sound = { _, time in time / 100_000_000 % 2 == 0 ? 0.25 : 0.5 }

    /// How much later than they were played these steps came, in milliseconds: the one in the middle of all.
    /// They all look the same, so it finds the one that is next to `about`.
    private static func lateness(_ steps: [Int64], about: Int) -> Double {
        let about = Double(about)
        let all = steps.map { step in
            let off = Double(step % 100_000_000) / 1e6 - about
            return about + off - 100 * (off / 100).rounded()
        }.sorted()
        return all.isEmpty ? .nan : all[all.count / 2]
    }

    /// When a sound left that was played at these steps, from the packets of a stream with one or two
    /// channels.
    private static func steps(in packets: [(arrival: Int64, bytes: [UInt8])], channels: Int) -> [Int64] {
        var steps: [Int64] = []
        var wasHigh: Bool?
        for packet in packets where packet.bytes.count == 12 + 48 * channels * 3 {
            for i in 0..<48 {
                let place = 12 + i * channels * 3
                let value =
                    Double(
                        Int(Int8(bitPattern: packet.bytes[place])) << 16 | Int(packet.bytes[place + 1]) << 8)
                    / Double(1 << 23)
                guard value > 0.2 else {
                    wasHigh = nil
                    continue
                }
                let isHigh = value > 0.375
                // It is about the first frame of a packet: that one waits longest.
                if let wasHigh, wasHigh != isHigh { steps.append(packet.arrival + Int64(i) * 1_000_000 / 48) }
                wasHigh = isHigh
            }
        }
        return steps
    }

    private func choose(_ sending: Int, _ receiving: Int, _ talker: Computer, _ listener: Computer) throws {
        var setups = [talker.engine.setup!, listener.engine.setup!]
        setups[0].sendDelay = sending
        setups[1].receiveDelay = receiving
        try talker.engine.change(to: setups[0])
        try listener.engine.change(to: setups[1])
        usleep(1_200_000)
    }

    /// `false`: something was more than 0.6 ms away from what somebody has chosen, or the engine says so.
    /// How often sound was missing so far, on both sides.
    private static func gaps(_ talker: Computer, _ listener: Computer) -> Int? {
        // There is only one stream, so it lies on the first timeline.
        let sides = [
            talker.card.now.toNetwork?.status, listener.card.now.fromNetwork?.shared(0).status,
        ].compactMap(\.self)
        // Without both of them nobody could say that there was none.
        guard sides.count == 2, sides.allSatisfy(\.isPlaying) else { return nil }
        return sides[0].dropouts + sides[1].dropouts
    }

    /// What both say about their delay, in milliseconds.
    private static func said(_ talker: Computer, _ listener: Computer) -> [Double] {
        [talker.engine.report.outgoingDelay, listener.engine.report.incoming[0].delay]
            .map { Double($0 ?? 0) / 1e6 }
    }

    private static func isAbout(_ sending: Int, _ receiving: Int, _ delays: [Double]) -> Bool {
        abs(delays[0] - Double(sending)) < 0.6 && abs(delays[1] - Double(receiving)) < 0.6
    }

    private func measure(
        _ sending: Int, _ receiving: Int, _ talker: Computer, _ listener: Computer, _ packets: Listener
    ) -> Bool {
        packets.forget()
        _ = listener.thread.takeSteps()
        usleep(2_000_000)
        let sent = Self.lateness(Self.steps(in: packets.withTimes, channels: 2), about: sending)
        // From the one card to the other one. The packet is in both numbers, but only once here.
        let heard = Self.lateness(listener.thread.takeSteps(), about: sending - 1 + receiving)
        let received = heard - (sent - 1)
        let said = Self.said(talker, listener)
        let reserve = Double(listener.engine.report.incoming[0].leastReserve ?? 0) / 1e6
        let blocks = [talker.card.now.frames[.toNetwork], listener.card.now.frames[.fromNetwork]]
            .map { $0 ?? 0 }
        print("""
            Delay \(sending) and \(receiving) ms: sent \(sent.text(2)) (says \(said[0].text(2))), \
            received \(received.text(2)) (says \(said[1].text(2))), smallest reserve \(reserve.text(2)), \
            blocks of \(blocks)
            """)
        // What was left with a shorter delay before that does not count any more.
        let hasNewReserve = reserve > (receiving < 50 ? 0 : Double(receiving) - 20)
        return hasNewReserve && Self.isAbout(sending, receiving, said)
            && Self.isAbout(sending, receiving, [sent, received])
    }

    @Test("The delay that somebody chooses is the one that is heard, in both directions", .isInTime)
    func delays() throws {
        let network = LoopbackNetwork()
        network.startClock()
        let listener = try Computer(network, "Here", group: nil, channels: 2)
        let talker = try Computer(network, "There", group: 1, channels: 2, playing: Self.clicks)
        let packets = Listener(address(LoopbackNetwork.group(1)), network.port)
        defer {
            [listener, talker].forEach { $0.end() }
            network.close()
            packets.stop()
        }
        try listener.choose(["There"])
        #expect(until { listener.states == [.playing] })
        for (sending, receiving) in [
            (10, 10), (3, 10), (5, 10), (50, 10), (10, 3), (10, 5), (10, 50), (3, 3), (100, 500),
        ] {
            // This computer also does other things. If that leaves a gap, it takes a little more by itself,
            // and what was measured before and after is not the same. And if the card was late before it has
            // begun, it begins with more, and says so. So only a try without any of that counts, and that one
            // has to be right at once. A new choice begins from the start.
            var (isRight, settling, measuring, larger, tries) = (nil as Bool?, 0, 0, 0, 0)
            while isRight == nil, tries < 10 {
                tries += 1
                try choose(20, 20, talker, listener)
                let first = Self.gaps(talker, listener)
                try choose(sending, receiving, talker, listener)
                let second = Self.gaps(talker, listener)
                let result = measure(sending, receiving, talker, listener, packets)
                // `nil`: right now nothing is playing at all, so there is a gap at this very moment.
                guard let first, let second, let third = Self.gaps(talker, listener) else {
                    measuring += 1
                    continue
                }
                (settling, measuring) = (settling + second - first, measuring + third - second)
                let said = Self.said(talker, listener)
                let isLarger = said[0] > Double(sending) + 0.6 || said[1] > Double(receiving) + 0.6
                if third == first, isLarger { larger += 1 }
                if third == first, !isLarger { isRight = result }
            }
            let gaps = "\(settling) gaps before and \(measuring) while it was measured"
            let what = "\(tries) tries, \(gaps), \(larger) times with more than was chosen"
            print("Delay \(sending) and \(receiving) ms: \(what)")
            #expect(isRight == true, "\(sending) and \(receiving) ms: \(what)")
        }
        // All the time the stream went on without a gap.
        #expect(listener.engine.report.incoming[0].lost == 0)
        #expect(listener.states == [.playing] && talker.engine.report.light == .green)
    }

    @Test("At 3 ms in both directions there is no gap as long as a reserve is shown", .isInTime)
    func shortestDelay() throws {
        let network = LoopbackNetwork()
        network.startClock()
        let listener = try Computer(network, "Here", group: nil, channels: 8)
        let talker = try Computer(network, "There", group: 1, channels: 8)
        defer {
            [listener, talker].forEach { $0.end() }
            network.close()
        }
        try listener.choose(["There"])
        for computer in [listener, talker] {
            var setup = computer.engine.setup!
            (setup.sendDelay, setup.receiveDelay) = (3, 3)
            try computer.engine.change(to: setup)
        }
        usleep(1_500_000)
        #expect(until { listener.states == [.playing] })
        let outgoing = try #require(talker.card.now.toNetwork)
        #expect(until { listener.thread.isRight(for: 0.1) })
        for _ in 0..<15 {
            let before = (outgoing.status.dropouts, listener.engine.report.incoming[0])
            _ = outgoing.takeLeastReserve()
            let isRight = listener.thread.isRight(for: 2)
            usleep(300_000)
            let (after, sent) = (listener.engine.report.incoming[0], outgoing.takeLeastReserve() ?? 0)
            let reserves = [sent, after.leastReserve ?? 0].map { (Double($0) / 1e6).text(2) }
            print("""
                3 ms: \(isRight ? "no gap" : "a gap"), smallest reserves \(reserves), \
                late \(after.late), lost \(after.lost)
                """)
            // This computer also does other things. So a gap may happen, but never without a word about it.
            let isSaid = sent == 0 || after.leastReserve == 0 || outgoing.status.dropouts > before.0
                || after.late > before.1.late || after.lost > before.1.lost
            #expect(isRight || isSaid)
        }
    }

    @Test("One stream has a delay of its own, and the other one does not notice when somebody changes it")
    func ownDelay() throws {
        let network = LoopbackNetwork()
        network.startClock()
        let listener = try Computer(network, "Here", group: nil, channels: 4)
        let talkers = try (0..<2).map { i in
            try Computer(
                network, "T\(i)", group: 10 * (i + 1), channels: 2, playing: i == 0 ? Self.clicks : nil)
        }
        defer {
            (talkers + [listener]).forEach { $0.end() }
            network.close()
        }
        try listener.choose(["T0", "T1"])
        #expect(until { listener.states == [.playing, .playing] })
        try listener.engine.change(delay: 60, of: 0)
        usleep(1_500_000)
        _ = listener.thread.takeSteps()
        usleep(2_000_000)
        let heard = Self.lateness(listener.thread.takeSteps(), about: 69)
        let reports = listener.engine.report.incoming
        print("A delay of its own of 60 ms: heard after \(heard.text(2)) ms, with 9 for sending")
        #expect(abs(heard - 69) < 0.8, "\(reports)")
        #expect(
            abs(Double(reports[0].delay ?? 0) / 1e6 - 60) < 0.6
                && abs(Double(reports[1].delay ?? 0) / 1e6 - 10) < 0.6)
        try listener.engine.change(delay: 20, of: 0)
        #expect(until { abs(Double(listener.engine.report.incoming[0].delay ?? 0) / 1e6 - 20) < 0.6 })
        #expect(
            listener.engine.report.incoming[1].leastReserve ?? 0 > 0 && listener.card.now.inputOpenings == 1)
    }
}

/// Without giving away the thread. `false`: it took too long.
private func until(_ seconds: Double = 12, _ isTrue: () -> Bool) -> Bool {
    let end = HostClock.now + Int64(seconds * 1e9)
    while !isTrue() {
        if HostClock.now > end { return false }
        usleep(5000)
    }
    return true
}

/// It never ran out of sound. Whoever looks for data races is too slow for that.
private func hasReserve(_ report: IncomingReport) -> Bool {
    report.leastReserve ?? 0 > 0 || hasThreadSanitizer
}

extension Trait where Self == ConditionTrait {
    /// It is about milliseconds, and somebody who looks for data races has no such time.
    fileprivate static var isInTime: Self { .enabled(if: !hasThreadSanitizer) }
}
