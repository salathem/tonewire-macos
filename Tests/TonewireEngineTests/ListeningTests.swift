// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// What the engine does with streams from the network, in artificial time.
@Suite struct ListeningTests {
    /// A computer with 16 channels, and three devices that send.
    private func bench(sends: Bool = true, chosen: Int = 3) throws -> Bench {
        var setup = Setup.test(channels: 16)
        setup.sends = sends
        let bench = Bench(setup)
        for number in 1...3 {
            bench.network.announce("S\(number)", "239.69.40.\(number)", session: UInt64(number))
        }
        for entry in bench.network.now.found.prefix(chosen) { try bench.incoming.add(entry, setup) }
        return bench
    }

    private func arrives(_ bench: Bench, _ number: Int, _ state: StreamState?) {
        bench.network.change {
            $0.arriving["239.69.40.\(number):5004"] = state.map { StreamStatus(state: $0) }
        }
    }

    private func states(_ bench: Bench) -> [IncomingState] { bench.report.incoming.map(\.state) }

    /// Which channel of which slot lies on this input, the first one is 0.
    private func lies(_ bench: Bench, _ input: Int) -> [Int]? {
        bench.worker.listening?.fromNetwork.source(of: input).map { [$0.slot, $0.channel] }
    }

    @Test("Nobody has chosen anything: it is as if there were no inputs. It only collects what is announced")
    func nothingChosen() throws {
        let bench = try bench(chosen: 0)
        bench.run(600)
        #expect(bench.light == .green && bench.report.incoming.isEmpty)
        #expect(bench.network.now.inlets == 0 && bench.card.now.inputOpenings == 0)
        #expect(bench.network.now.openSearches == 1)
    }

    @Test("Three streams, and the one in the middle is switched off. Nobody else notices, and it comes back")
    func middleGoes() throws {
        let bench = try bench()
        bench.run(20)
        #expect(states(bench) == [.playing, .playing, .playing] && bench.light == .green)
        #expect(bench.card.hasOpenInputs && bench.card.now.mistakes == 0)
        let wanted = bench.network.now.wanted
        #expect(wanted.map(\.slot) == [0, 1, 2] && wanted.map(\.group).last == "239.69.40.3")
        arrives(bench, 2, .gone)
        bench.run(1)
        #expect(states(bench) == [.playing, .checking, .playing])
        bench.run(600)
        #expect(states(bench) == [.playing, .missing, .playing])
        // The light is about what goes out.
        #expect(bench.light == .green && bench.report.incoming[1].stream.inputs == 3...4)
        arrives(bench, 2, .playing)
        bench.run(1)
        #expect(states(bench) == [.playing, .playing, .playing])
        #expect(bench.network.now.wishes == 1 && bench.network.now.inlets == 1)
        #expect(bench.card.now.inputOpenings == 1 && bench.card.now.openings == 1)
    }

    @Test("Somebody removes the one in the middle and adds others. Those that stay are not touched")
    func changesList() throws {
        let bench = try bench()
        bench.run(20)
        #expect(lies(bench, 4) == [2, 0] && lies(bench, 5) == [2, 1] && lies(bench, 6) == nil)
        bench.incoming.remove(1)
        bench.run(1)
        #expect(states(bench) == [.playing, .playing] && bench.network.now.wanted.map(\.slot) == [0, 2])
        #expect(lies(bench, 2) == nil && lies(bench, 3) == nil && lies(bench, 4) == [2, 0])
        try bench.incoming.add(found("New", "239.69.50.1", channels: 8), bench.setup!)
        bench.run(5)
        #expect(states(bench) == [.playing, .playing, .missing])
        #expect(bench.report.incoming.last?.stream.inputs == 7...14 && lies(bench, 6) == [1, 0])
        #expect(bench.network.now.inlets == 1 && bench.card.now.inputOpenings == 1)
        // In one single moment another one takes the same slot, at another place. First the old one fades
        // out.
        bench.incoming.remove(0)
        try bench.incoming.add(found("Other", "239.69.50.2", channels: 1), bench.setup!)
        bench.look()
        #expect(lies(bench, 0) == nil)
        bench.run(1)
        #expect(lies(bench, 0) == [0, 0] && lies(bench, 1) == nil && lies(bench, 4) == [2, 0])
        for slot in [0, 1, 2] { bench.incoming.remove(slot) }
        bench.run(1)
        #expect(!bench.card.hasOpenInputs && bench.network.now.wanted.isEmpty && bench.card.isOpen)
    }

    @Test(
        "Everything that a stream can be, and what the user learns",
        arguments: [
            (StreamState.playing, IncomingState.playing), (.silent, .silent), (.gone, .missing),
            (.searching, .missing),
            (.otherChannels(8), .otherChannels(8)), (.otherRate(44_100), .otherRate(44_100)),
            (.otherPayloadType(97), .unreadable), (.unreadable, .unreadable),
        ])
    func everyState(_ pair: (arrives: StreamState, shown: IncomingState)) throws {
        let bench = try bench(chosen: 1)
        arrives(bench, 1, pair.arrives)
        bench.run(2)
        // Usually it changes again in a moment. That is not worth an alarm.
        #expect(states(bench) == [pair.shown.isFine ? pair.shown : .checking])
        bench.run(12)
        #expect(states(bench) == [pair.shown])
    }

    @Test("Only listening: nothing goes out, nobody is asked, and the light is about what comes in")
    func onlyListens() throws {
        let bench = try bench(sends: false, chosen: 0)
        bench.card.change { ($0.permission, $0.answer) = (.undecided, nil) }
        bench.run(5)
        #expect(bench.light == .orange(.nothingChosen))
        try bench.incoming.add(bench.network.now.found[0], bench.setup!)
        try bench.incoming.add(bench.network.now.found[1], bench.setup!)
        bench.run(2)
        #expect(bench.light == .green && !bench.report.isSending && bench.report.descriptions.isEmpty)
        let (card, network) = (bench.card.now, bench.network.now)
        #expect(network.outlets == 0 && card.openings == 0 && card.questions == 0 && bench.card.hasOpenInputs)
        arrives(bench, 2, nil)
        // A moment is not worth an alarm.
        bench.run(1)
        #expect(bench.light == .green)
        bench.run(10)
        #expect(bench.light == .orange(.incoming(name: "S2", .missing)))
        arrives(bench, 2, .silent)
        bench.run(1)
        #expect(bench.light == .green)
        bench.network.change { $0.problem = .noAddress }
        bench.run(1)
        #expect(bench.light == .orange(.network(.noAddress)) && states(bench)[0] == .network(.noAddress))
        bench.network.change { $0.problem = nil }
        bench.card.restart()
        bench.run(3)
        #expect(bench.light == .orange(.preparing))
        bench.card.change { $0.isLoaded = true }
        #expect(bench.until(3) { bench.light == .green } != nil)
    }

    @Test("What goes out and what comes in never disturb each other")
    func apart() throws {
        let bench = try bench(chosen: 2)
        bench.run(20)
        func inputs() -> [Int] { [bench.network.now.inlets, bench.card.now.inputOpenings] }
        // Another name and another address: only what goes out begins anew.
        bench.setup?.name = "Other"
        bench.setup?.firstGroup = address("239.69.20.1")
        bench.run(1)
        #expect(bench.light != .green && states(bench) == [.playing, .playing])
        bench.run(20)
        #expect(bench.light == .green && bench.network.now.outlets == 2 && inputs() == [1, 1])
        // Nothing goes out any more, and then again.
        bench.setup?.sends = false
        bench.run(5)
        #expect(bench.network.now.open.isEmpty && !bench.card.isOpen && inputs() == [1, 1])
        #expect(bench.light == .green)
        bench.setup?.sends = true
        bench.run(20)
        #expect(bench.light == .green && inputs() == [1, 1] && states(bench) == [.playing, .playing])
        // The microphone is forbidden. That is only about what goes out.
        bench.card.change { $0.permission = .denied }
        bench.run(5)
        #expect(bench.light == .orange(.microphoneDenied) && states(bench) == [.playing, .playing])
        #expect(!bench.card.isOpen && bench.card.hasOpenInputs)
        bench.card.change { $0.permission = .granted }
        bench.run(2)
        // Other streams: only what comes in.
        let before = (bench.network.now.outlets, bench.card.now.openings)
        bench.incoming.remove(0)
        bench.run(5)
        #expect((bench.network.now.outlets, bench.card.now.openings) == before && bench.light == .green)
        // Another cable, and other channels: now both of them.
        bench.setup?.interface = "en8"
        bench.run(20)
        #expect(bench.network.now.openInlets.count == 1 && inputs()[0] == 2 && states(bench) == [.playing])
        bench.setup?.channels = 32
        bench.run(20)
        #expect(states(bench) == [.playing] && bench.light == .green && bench.card.now.mistakes == 0)
        #expect(bench.card.now.openedChannels == [.toNetwork: 32, .fromNetwork: 32])
        #expect(bench.network.now.openInlets.count == 1 && bench.network.now.openSearches == 1)
    }

    @Test("Another delay: no stream begins anew, neither one that goes out nor one that comes in")
    func changesDelay() throws {
        let bench = try bench(chosen: 2)
        bench.run(20)
        let inputs = try #require(bench.worker.listening?.fromNetwork)
        #expect(bench.card.now.frames == [.toNetwork: 128, .fromNetwork: 128])
        #expect(inputs.shared(0).minimumDelay == 10_000_000)
        #expect(bench.worker.sending?.toNetwork.minimumDelay == 9_000_000)
        for (sending, receiving, frames) in [
            (4, 10, 64), (3, 50, 32), (100, 500, 256), (5, 3, 32), (10, 10, 128),
        ] {
            (bench.setup!.sendDelay, bench.setup!.receiveDelay) = (sending, receiving)
            bench.run(1)
            // Without its last millisecond, in which the packet is filled.
            #expect(
                bench.worker.sending?.toNetwork.minimumDelay == Int64(sending - 1) * FrameTime.millisecond)
            #expect(inputs.shared(0).minimumDelay == Int64(receiving) * FrameTime.millisecond)
            #expect(bench.card.now.frames == [.toNetwork: frames, .fromNetwork: frames])
            #expect(bench.light == .green && states(bench) == [.playing, .playing])
        }
        // One of them alone. It gets a buffer of its own, and the other one stays where it is.
        bench.incoming.change(delay: 80, of: 1)
        bench.run(1)
        #expect(inputs.alone(1).minimumDelay == 80_000_000 && inputs.alone(1).source(of: 1)?.channel == 1)
        #expect(lies(bench, 0) == [0, 0] && lies(bench, 2) == [1, 0] && inputs.shared(0).source(of: 2) == nil)
        bench.incoming.change(delay: 90, of: 1)
        bench.look()
        #expect(inputs.alone(1).minimumDelay == 90_000_000 && inputs.alone(1).source(of: 1) != nil)
        bench.incoming.change(delay: nil, of: 1)
        bench.run(1)
        #expect(lies(bench, 2) == [1, 0] && inputs.alone(1).source(of: 0) == nil)
        #expect(
            bench.network.now.outlets == 1 && bench.network.now.inlets == 1 && bench.network.now.wishes == 1)
        #expect(bench.lights.map(\.light) == [.orange(.checkingAddress), .green])
    }

    @Test(
        "The system had no thread for the receiver. After a minute it begins anew, and what goes out does not"
    )
    func receiverIsStuck() throws {
        let bench = try bench(sends: false, chosen: 1)
        bench.run(20)
        bench.network.change { $0.problem = .system(35) }
        bench.run(59)
        #expect(bench.network.now.inlets == 1)
        bench.run(3)
        #expect(bench.network.now.inlets == 2 && bench.network.now.openInlets == [2])
        #expect(bench.network.now.wanted.count == 1)
        bench.network.change { $0.problem = nil }
        bench.run(20)
        #expect(states(bench) == [.playing] && bench.light == .green)
    }

    @Test("Nobody hears himself, not even if his own address becomes the one that he listens to")
    func ownStream() throws {
        let bench = try bench(chosen: 2)
        bench.run(20)
        bench.setup?.firstGroup = address("239.69.40.1")
        bench.run(5)
        // The setup has two streams now, at 239.69.40.1 and 239.69.40.2.
        #expect(
            states(bench) == [.own, .own] && bench.network.now.wanted.isEmpty && !bench.card.hasOpenInputs)
        bench.setup?.firstGroup = address("239.69.10.1")
        bench.run(5)
        #expect(states(bench) == [.playing, .playing])
    }

    @Test("The card has fewer channels than the streams need. What fits plays")
    func tooFewInputs() throws {
        let bench = try bench()
        bench.setup?.channels = 4
        bench.run(20)
        #expect(states(bench) == [.playing, .playing, .tooFewInputs(0)])
        bench.setup?.channels = 16
        bench.run(20)
        #expect(states(bench) == [.playing, .playing, .playing])
        try bench.incoming.add(found("Wide", "239.69.40.4", channels: 8), bench.setup!)
        bench.network.change {
            $0.arriving["239.69.40.4:5004"] = StreamStatus(state: .playing, lost: 5, late: 3)
        }
        bench.setup?.channels = 8
        bench.run(20)
        #expect(states(bench).last == .tooFewInputs(2) && bench.report.incoming.last?.lost == 5)
        #expect(bench.report.incoming.last?.late == 3 && bench.report.incoming.last?.state.isPlaying == true)
    }

    @Test(
        "The source begins again at another address, and is followed. A false announcement before that is not"
    )
    func follows() throws {
        let bench = try bench(sends: false, chosen: 2)
        bench.run(20)
        // Somebody else says that the first one is elsewhere, but it still plays.
        bench.network.announce("S1", "239.69.66.6", session: 1)
        bench.run(60)
        #expect(bench.followed.isEmpty && states(bench) == [.playing, .playing])
        // Now it really goes. For five seconds nothing happens, and what was said before is not believed.
        arrives(bench, 1, nil)
        bench.run(20)
        #expect(bench.followed.isEmpty && states(bench) == [.missing, .playing])
        bench.network.change { $0.found.removeAll { $0.stream.name == "S1" } }
        bench.network.announce("S1 new", "239.69.70.1", port: 6000, session: 1)
        bench.run(3)
        #expect(bench.followed.count == 1 && states(bench) == [.playing, .playing] && bench.light == .green)
        let stream = bench.incoming.streams[0]
        #expect(stream.name == "S1 new" && stream.group == address("239.69.70.1") && stream.inputs == 1...2)
        #expect(bench.network.now.wanted.map(\.port) == [6000, 5004])
        // Something like it, but it has eight channels, and not even the same name.
        bench.network.change { $0.arriving["239.69.70.1:6000"] = nil }
        bench.run(1)
        bench.network.change { $0.found.removeAll { $0.stream.name == "S1 new" } }
        bench.network.announce("S1", "239.69.70.2", channels: 8, session: 1)
        bench.run(20)
        #expect(states(bench) == [.missing, .playing] && bench.followed.count == 1)
        // The same one with eight channels. There is no room for them next to the other one.
        bench.network.announce("S1 new", "239.69.70.3", channels: 8, session: 1)
        bench.run(3)
        #expect(states(bench) == [.playing, .playing] && bench.light == .green)
        #expect(bench.incoming.streams.map(\.inputs) == [3...4, 5...12])
        // Only a new name.
        bench.network.announce("S2 new", "239.69.40.2", session: 2)
        bench.run(3)
        #expect(bench.incoming.streams[0].name == "S2 new" && states(bench) == [.playing, .playing])
    }

    /// From now on this device sends something else, and announces something, perhaps the same.
    private func sends(
        _ bench: Bench, _ number: Int, _ channels: Int, _ format: SampleFormat = .l24, announced: Int? = nil
    ) {
        let group = "239.69.40.\(number)"
        bench.network.change {
            $0.sent["\(group):5004"] = PretendedNetwork.Sound(channels: channels, format: format)
        }
        bench.network.announce(
            "S\(number)", group, channels: announced ?? channels, format: format.name, session: UInt64(number)
        )
    }

    @Test(
        "A device sends other channels or another format: it is connected again by itself, and nobody moves")
    func otherSound() throws {
        let bench = try bench()
        bench.run(20)
        sends(bench, 1, 8)
        bench.run(1.5)
        #expect(states(bench) == [.checking, .playing, .playing] && bench.followed.isEmpty)
        bench.run(2.5)
        #expect(states(bench) == [.playing, .playing, .playing])
        #expect(bench.incoming.streams.map(\.name) == ["S2", "S3", "S1"])
        #expect(bench.incoming.streams.map(\.inputs) == [3...4, 5...6, 7...14])
        #expect(lies(bench, 0) == nil && lies(bench, 6) == [0, 0] && lies(bench, 13) == [0, 7])
        #expect(lies(bench, 2) == [1, 0] && lies(bench, 5) == [2, 1])
        // Fewer again: it stays where it is now. Then another format, and that changes no input at all.
        sends(bench, 1, 2)
        bench.run(4)
        #expect(bench.incoming.streams.map(\.inputs) == [3...4, 5...6, 7...8] && lies(bench, 8) == nil)
        sends(bench, 1, 2, .l16)
        bench.run(4)
        #expect(states(bench) == [.playing, .playing, .playing])
        #expect(bench.incoming.streams[2].format == .l16 && bench.followed.count == 3)
        #expect(bench.network.now.wanted.first { $0.slot == 0 }?.expected.format == .l16)
        #expect(
            bench.network.now.inlets == 1 && bench.card.now.inputOpenings == 1 && bench.card.now.openings == 1
        )
    }

    @Test("There is no room for the new channels: it stays in the list and says so, until it fits again")
    func noRoom() throws {
        let bench = try bench()
        for number in 4...7 {
            let entry = found("S\(number)", "239.69.40.\(number)", session: UInt64(number))
            bench.network.announce("S\(number)", "239.69.40.\(number)", session: UInt64(number))
            try bench.incoming.add(entry, bench.setup!)
        }
        bench.run(20)
        let before = bench.incoming
        sends(bench, 1, 8)
        bench.run(9)
        #expect(states(bench).first == .checking)
        bench.run(3)
        #expect(states(bench).first == .refused(.noInputs(free: 2), channels: 8) && bench.incoming == before)
        #expect(states(bench).dropFirst().allSatisfy { $0 == .playing })
        // The device is as before again.
        sends(bench, 1, 2)
        bench.run(1)
        #expect(states(bench).first == .playing && bench.followed.isEmpty)
        // Once more, and now somebody makes room.
        sends(bench, 1, 8)
        bench.run(13)
        #expect(states(bench).first?.isImpossible == true)
        for slot in [4, 5, 6] { bench.incoming.remove(slot) }
        bench.run(4)
        #expect(states(bench).allSatisfy { $0 == .playing })
        #expect(bench.incoming.streams.map(\.inputs) == [3...4, 5...6, 7...8, 9...16])
        // Somebody removes it while it does not fit. Then it never comes back by itself.
        sends(bench, 2, 8)
        bench.run(13)
        #expect(states(bench).first?.isImpossible == true)
        bench.incoming.remove(1)
        bench.run(30)
        #expect(bench.incoming.streams.count == 3)
    }

    @Test("What is announced does not fit the packets, or nothing arrives at all: nothing changes")
    func wrongAnnouncement() throws {
        let bench = try bench(chosen: 2)
        bench.run(20)
        let before = bench.incoming
        // It still plays with two channels.
        sends(bench, 1, 2, announced: 8)
        bench.run(30)
        #expect(states(bench) == [.playing, .playing])
        // Now it sends four.
        sends(bench, 1, 4, announced: 8)
        bench.run(30)
        #expect(states(bench) == [.otherChannels(4), .playing])
        // The cable is out, and meanwhile somebody announces something else for this address.
        bench.network.change { content in
            content.sent = [:]
            content.arriving["239.69.40.1:5004"] = nil
        }
        bench.run(60)
        #expect(states(bench) == [.missing, .playing] && bench.incoming == before && bench.followed.isEmpty)
        arrives(bench, 1, .playing)
        bench.run(1)
        #expect(states(bench) == [.playing, .playing])
    }

    @Test("Every device has a timeline of its own, and nobody is moved while he plays") func timelines()
        throws
    {
        let bench = try bench(chosen: 2)
        bench.network.announce("Other", "239.69.40.9", source: "192.0.2.51", session: 9)
        try bench.incoming.add(
            found("Other", "239.69.40.9", source: "192.0.2.51", session: 9), bench.setup!)
        bench.run(20)
        func wanted() -> [Int] { bench.network.now.wanted.map(\.timeline) }
        #expect(wanted() == [0, 0, 1] && states(bench) == [.playing, .playing, .playing])
        #expect(bench.network.now.timings.count == 8 && bench.network.now.timings[0].closeness == 5_000_000)
        let inputs = try #require(bench.worker.listening?.fromNetwork)
        #expect(lies(bench, 0) == [0, 0] && lies(bench, 4) == [2, 0])
        #expect(inputs.shared(0).source(of: 4) == nil && inputs.shared(1).source(of: 4)?.slot == 2)
        // The second one of the first device drifts away, whatever its device says. Now it has a timeline of
        // its own. Once may also have been a jam.
        for drifts in 1...2 {
            #expect(wanted() == [0, 0, 1])
            bench.network.change {
                $0.arriving["239.69.40.2:5004"] = StreamStatus(state: .gone, drifts: drifts)
            }
            bench.run(1.5)
        }
        #expect(wanted() == [0, 2, 1] && lies(bench, 2) == [1, 0] && inputs.shared(2).source(of: 2) != nil)
        #expect(lies(bench, 0) == [0, 0] && lies(bench, 4) == [2, 0])
        arrives(bench, 2, .playing)
        bench.run(60)
        #expect(wanted() == [0, 2, 1] && states(bench) == [.playing, .playing, .playing])
        // One that was entered by hand. When its packets come, they show that it is from the first device.
        try bench.incoming.add(
            "Hand", group: "239.69.42.1", port: 5004, format: .l24, channels: 1, bench.setup!)
        bench.run(1)
        #expect(wanted() == [0, 2, 1, 3])
        bench.network.change { content in
            content.origins["239.69.42.1:5004"] = address("192.0.2.50")
            content.arriving["239.69.42.1:5004"] = StreamStatus(state: .searching, bytesPerFrame: 3)
        }
        bench.run(1)
        #expect(wanted() == [0, 2, 1, 0])
        bench.network.change { $0.arriving["239.69.42.1:5004"] = StreamStatus(state: .playing) }
        bench.run(1)
        #expect(states(bench) == [.playing, .playing, .playing, .playing] && lies(bench, 6) == [3, 0])
        // Another delay changes how long they wait for each other, and nothing else.
        let wishes = bench.network.now.wishes
        bench.setup?.receiveDelay = 200
        bench.run(1)
        #expect(bench.network.now.timings[0].patience > 100_000_000 && bench.network.now.wishes == wishes)
    }

    @Test("The card takes nothing: that is said at every stream that would play")
    func cardTakesNothing() throws {
        let bench = try bench(chosen: 2)
        arrives(bench, 2, nil)
        bench.card.change { $0.failure = 7 }
        bench.run(30)
        #expect(states(bench) == [.card(.cardFails(7)), .missing])
        bench.card.change { $0.failure = nil }
        bench.run(6)
        #expect(states(bench) == [.playing, .missing])
    }

    @Test("The driver is older than the app: as long as it works, that is only a remark")
    func outdatedDriver() {
        let bench = Bench()
        bench.run(20)
        #expect(!bench.report.isCardOutdated)
        bench.card.change { $0.driver.version = 0 }
        bench.run(2)
        #expect(bench.light == .green && bench.report.isCardOutdated)
        bench.card.change { $0.isMute = true }
        #expect(bench.until(30) { bench.light == .orange(.cardOutdated) } != nil)
        // Whoever does not say anything is not old.
        bench.card.change { ($0.driver.version, $0.isMute) = (nil, false) }
        bench.run(10)
        #expect(bench.light == .green && !bench.report.isCardOutdated)
    }

    @Test("Hours in which anything can happen on both sides", arguments: 1...10)
    func chaos(_ seed: UInt64) throws {
        var random = SeededRandom(seed)
        let bench = try bench()
        var number = 10
        for _ in 0..<60 {
            for _ in 0..<Int.random(in: 1...5, using: &random) {
                switch Int.random(in: 0..<16, using: &random) {
                case 0: bench.card.restart()
                case 1: bench.card.change { $0.failure = 5 }
                case 2: bench.card.change { $0.isMute = true }
                case 3: bench.card.change { $0.driver.channels = 8 }
                case 4: bench.network.change { $0.problem = [.noAddress, .system(5)].randomElement() }
                case 5: arrives(bench, Int.random(in: 1...3, using: &random), .gone)
                case 6: arrives(bench, Int.random(in: 1...3, using: &random), .otherChannels(4))
                case 7: bench.setup?.sends.toggle()
                case 8: bench.setup?.channels = [2, 16, 64].randomElement(using: &random)!
                case 9: bench.setup?.interface = ["en7", "en8"].randomElement(using: &random)!
                case 10: bench.incoming.remove(Int.random(in: 0..<8, using: &random))
                case 11:
                    number += 1
                    let channels = Int.random(in: 1...8, using: &random)
                    let port = UInt16(6000 + number)
                    let new = found("New", "239.69.41.\(number % 250 + 1)", port: port, channels: channels)
                    try? bench.incoming.add(new, bench.setup!)
                case 12: bench.asleep += 100 * FrameTime.second
                case 13: bench.setup?.receiveDelay = Int.random(in: 3...500, using: &random)
                case 14:
                    let delay = Bool.random(using: &random) ? nil : Int.random(in: 3...500, using: &random)
                    bench.incoming.change(delay: delay, of: Int.random(in: 0..<8, using: &random))
                default: bench.card.change { $0.permission = .denied }
                }
                bench.run(Double.random(in: 0.25...10, using: &random)) {
                    let (card, network) = (bench.card.now, bench.network.now)
                    #expect(card.mistakes == 0 && network.open.count == (bench.setup!.sends ? 1 : 0))
                    #expect(network.openInlets.count <= 1 && network.openSearches == 1)
                    #expect(bench.report.incoming.map(\.stream) == bench.incoming.streams)
                    // Nobody is told that something plays that cannot play.
                    if network.problem != nil {
                        #expect(!bench.report.incoming.contains { $0.state == .playing })
                    }
                }
            }
            bench.card.change { content in
                (content.isLoaded, content.failure, content.isMute) = (true, nil, false)
                content.permission = .granted
            }
            bench.network.change { $0.problem = nil }
            for stream in 1...3 { arrives(bench, stream, .playing) }
            let healed = bench.until(25) {
                let first = bench.report.incoming.filter { $0.stream.name.hasPrefix("S") }
                let fits = first.filter { $0.stream.inputs.upperBound <= bench.setup!.channels }
                let (sends, card) = (bench.setup!.sends, bench.setup!.channels)
                return fits.allSatisfy { $0.state == .playing } && (!sends || bench.light == .green)
                    && bench.card.isOpen == sends
                    && bench.card.hasOpenInputs == !bench.incoming.streams.isEmpty
                    && everythingLies(bench, on: card)
            }
            #expect(healed != nil, "\(bench.light) \(bench.report.incoming)")
        }
    }

    /// Every stream is on its inputs, in its buffer, and nothing else is anywhere.
    private func everythingLies(_ bench: Bench, on card: Int) -> Bool {
        guard bench.worker.listening != nil else { return false }
        var expected = [[Int]?](repeating: nil, count: card)
        for stream in bench.incoming.streams {
            for channel in 0..<stream.room(on: card) {
                expected[stream.firstInput - 1 + channel] = [stream.slot, channel]
            }
        }
        return (0..<card).allSatisfy { lies(bench, $0) == expected[$0] }
    }
}
