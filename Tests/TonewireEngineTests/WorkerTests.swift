// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// What the engine does when something is missing, in artificial time.
@Suite struct WorkerTests {
    @Test("Nobody has set it up: nothing is opened, asked or sent")
    func notSetUp() {
        let bench = Bench(nil)
        bench.card.change { $0.permission = .undecided }
        bench.run(60)
        #expect(bench.light == .orange(.notSetUp) && bench.report.hasCard && !bench.report.isSending)
        let card = bench.card.now
        #expect(card.openings == 0 && card.questions == 0 && card.configurations == 0)
        #expect(bench.network.now.outlets == 0)
        bench.card.change { ($0.isInstalled, $0.isLoaded) = (false, false) }
        bench.run(2)
        #expect(!bench.report.hasCard)
    }

    @Test("Set up means that it sends, also silence. First it listens, and then the light is green")
    func sendsAlways() {
        let bench = Bench()
        bench.run(1)
        #expect(bench.light == .orange(.checkingAddress) && bench.card.isOpen)
        #expect(bench.until { bench.light == .green }.map { $0 <= 12 } == true)
        #expect(bench.report.isSending && !bench.report.isSounding && bench.report.programs.isEmpty)
        #expect(
            bench.report.descriptions.count == 1 && bench.report.descriptions[0].text.contains("s=Stage\r\n"))
        bench.run(3600)
        #expect(bench.lights.map(\.light) == [.orange(.checkingAddress), .green])
        let (card, network) = (bench.card.now, bench.network.now)
        // Nothing is ever done twice.
        #expect(
            card.openings == 1 && card.configurations == 0 && network.outlets == 1)
        #expect(bench.versions == [4_000_000_000])
    }

    @Test("Without a network clock the light is yellow. It comes, goes and comes back")
    func clockComesAndGoes() {
        let bench = Bench(hasClock: false)
        bench.run(20)
        #expect(bench.light == .yellow && bench.report.isSending)
        bench.network.change { $0.clock = PretendedNetwork.clock }
        bench.run(1)
        #expect(bench.light == .green)
        // Often it is back at once. Then nobody has to know.
        bench.network.loseClock()
        bench.run(9)
        #expect(bench.light == .green)
        bench.network.change { $0.clock = PretendedNetwork.clock }
        bench.run(5)
        bench.network.loseClock()
        bench.run(9)
        #expect(bench.light == .green)
        bench.run(2)
        #expect(bench.light == .yellow)
        bench.network.change { $0.clock = PretendedNetwork.clock }
        bench.run(1)
        #expect(bench.light == .green && bench.network.now.outlets == 1)
    }

    // MARK: - The card

    @Test("The driver is not there. As soon as it is, everything goes on, and the stream was never away")
    func driverComesLate() {
        let bench = Bench()
        bench.card.change { ($0.isInstalled, $0.isLoaded) = (false, false) }
        bench.run(120)
        #expect(bench.light == .orange(.cardNotInstalled) && !bench.report.hasCard && bench.report.isSending)
        // It is installed, but the audio system takes its time.
        bench.card.change { $0.isInstalled = true }
        bench.run(1)
        #expect(bench.light == .orange(.cardNotLoaded))
        bench.card.change { $0.isLoaded = true }
        #expect(bench.until(3) { bench.light == .green } != nil && bench.network.now.outlets == 1)
    }

    @Test("Right after a start the audio system may take a while. Nobody has to do anything")
    func driverIsStillLoading() {
        let bench = Bench()
        bench.card.change { $0.isLoaded = false }
        bench.run(19)
        #expect(bench.light == .orange(.preparing))
        bench.run(2)
        #expect(bench.light == .orange(.cardNotLoaded))
    }

    @Test("The card goes and comes back, again and again", arguments: [0.25, 1, 5, 600])
    func cardGoesAndComes(_ away: Double) {
        let bench = Bench()
        bench.run(20)
        for _ in 0..<5 {
            bench.card.change { $0.restart() }
            bench.card.tell()
            bench.run(away)
            bench.card.change { $0.isLoaded = true }
            // Without any message: it looks by itself.
            #expect(bench.until(3) { bench.card.isOpen && bench.light == .green } != nil)
            bench.run(5)
        }
        #expect(bench.card.now.mistakes == 0 && bench.network.now.outlets == 1)
        // A moment without the card that is over at once is no alarm.
        if away < 1 { #expect(bench.lights.map(\.light) == [.orange(.checkingAddress), .green]) }
    }

    @Test("Somebody restarts the audio system. It opens the card anew, also if it looks the same as before")
    func audioSystemRestarts() {
        let bench = Bench()
        bench.run(20)
        bench.card.restart()
        bench.card.change { $0.isLoaded = true }
        bench.card.tell()
        bench.run(1.5)
        #expect(
            bench.card.now.openings == 2 && !bench.card.now.broken.contains(.toNetwork)
                && bench.light == .green)
    }

    @Test("Somebody says that the card is broken, but it gives sound. Then nobody touches it")
    func onlyBlocksCount() {
        let bench = Bench()
        bench.run(20)
        bench.card.change { $0.seemsBroken = true }
        bench.run(600)
        #expect(bench.card.now.openings == 1 && bench.light == .green)
    }

    @Test("The card is open, but no block comes any more. Then it opens it anew, for ever")
    func mute() {
        let bench = Bench()
        bench.run(20)
        bench.card.change { $0.isMute = true }
        bench.run(4)
        #expect(bench.card.now.openings >= 2)
        #expect(bench.until(30) { bench.light == .orange(.cardFails(0)) } != nil)
        let before = bench.card.now.openings
        bench.run(700)
        // Not too often either: it stays open for two seconds, and closed for five.
        #expect((80...110).contains(bench.card.now.openings - before), "\(bench.card.now.openings - before)")
        bench.card.change { $0.isMute = false }
        #expect(bench.until(8) { bench.light == .green } != nil)
    }

    @Test(
        "The card cannot be opened: soon again at first, then every five seconds. The light has the number"
    )
    func cannotBeOpened() {
        let bench = Bench()
        bench.card.change { $0.failure = -66_748 }
        bench.run(10)
        #expect(bench.light == .orange(.cardFails(-66_748)))
        #expect((5...7).contains(bench.card.now.openings), "\(bench.card.now.openings)")
        bench.run(3600)
        #expect((700...740).contains(bench.card.now.openings), "\(bench.card.now.openings)")
        bench.card.change { $0.failure = nil }
        #expect(bench.until(6) { bench.light == .green } != nil && bench.card.now.mistakes == 0)
    }

    @Test("Messages that never stop do not make it hurry for ever")
    func floodOfNews() {
        let bench = Bench()
        bench.card.change { $0.failure = 1 }
        bench.run(600) { bench.card.tell() }
        #expect(bench.card.now.openings <= 610)
    }

    @Test("macOS asks for the microphone. It asks once, and waits until the user has answered")
    func permission() {
        let bench = Bench()
        bench.card.change { ($0.permission, $0.answer) = (.undecided, nil) }
        bench.run(300)
        #expect(bench.light == .orange(.microphoneQuestion))
        // As long as macOS asks, every call to the card would hang.
        #expect(bench.card.now.questions == 1 && bench.card.now.openings == 0)
        bench.card.change { $0.permission = .denied }
        bench.run(2)
        #expect(bench.light == .orange(.microphoneDenied) && bench.card.now.openings == 0)
        bench.card.change { $0.permission = .granted }
        bench.run(2)
        #expect(bench.light == .green && bench.card.now.mistakes == 0)
        // Somebody takes it back while it runs.
        bench.card.change { $0.permission = .denied }
        bench.run(2)
        #expect(bench.light == .orange(.microphoneDenied) && !bench.card.isOpen)
    }

    @Test("Without a microphone macOS has nothing to ask. But if that way is closed, it asks once")
    func withoutMicrophone() {
        let bench = Bench()
        bench.card.change { ($0.permission, $0.answer, $0.way) = (.denied, .granted, .shared) }
        bench.run(20)
        #expect(bench.light == .green && bench.report.way == .shared && bench.card.isOpen)
        #expect(bench.card.now.questions == 0 && bench.card.now.mistakes == 0)
        // The card refuses it from now on, and what was open is worth nothing.
        bench.card.change { ($0.way, $0.permission) = (.microphone(.lifeless), .undecided) }
        bench.card.change { $0.breakAll() }
        bench.run(10)
        #expect(bench.light == .green && bench.report.way == .microphone(.lifeless))
        #expect(bench.card.now.questions == 1 && bench.card.now.mistakes == 0)
        // Nobody knows the way of a card that is not there.
        bench.card.change { $0.isLoaded = false }
        bench.run(2)
        #expect(bench.report.way == nil)
    }

    @Test("Set up just now: the driver gets its name and its channels before the card is opened")
    func configures() {
        let bench = Bench(.test(name: "Hall", channels: 8))
        bench.card.change { $0.driver = CardState.Driver(name: "Tonewire", channels: 2) }
        bench.mayRename = true
        bench.run(2)
        let card = bench.card.now
        #expect(card.driver == CardState.Driver(name: "Hall", channels: 8) && card.configurations == 1)
        #expect(
            bench.card.isOpen && card.openedChannels[.toNetwork] == 8 && card.mistakes == 0
                && !bench.mayRename)
        #expect(bench.report.cardName == "Hall")
        // Somebody else changes the channels.
        bench.card.change { $0.driver.channels = 2 }
        bench.run(3)
        #expect(bench.card.now.driver.channels == 8 && bench.card.isOpen && bench.card.now.mistakes == 0)
    }

    @Test(
        "Any other time the card keeps its name, whatever it is: a new one would take it away from programs")
    func keepsItsName() {
        let bench = Bench(.test(name: "Hall", channels: 8))
        bench.card.change { $0.driver = CardState.Driver(name: "Tonewire", channels: 2) }
        bench.run(600)
        bench.card.restart()
        bench.card.change { $0.isLoaded = true }
        bench.run(600)
        // The channels it needs, the name it does not.
        let card = bench.card.now
        #expect(card.driver == CardState.Driver(name: "Tonewire", channels: 8) && card.names == 0)
        #expect(bench.light == .green && bench.report.cardName == "Tonewire" && card.configurations == 1)
    }

    @Test("The driver refuses at first. A wrong name is no reason for silence, wrong channels are")
    func driverRefuses() {
        let bench = Bench(.test(name: "Hall", channels: 8))
        bench.mayRename = true
        bench.card.change { ($0.driver, $0.refusals) = (CardState.Driver(name: "Old", channels: 8), .max) }
        bench.run(3600)
        #expect(bench.light == .green && bench.card.now.configurations == 4)

        bench.setup = .test(name: "Hall", channels: 4)
        bench.run(30)
        #expect(bench.light == .orange(.cardFails(0)) && !bench.card.isOpen && bench.card.now.mistakes == 0)
        bench.card.change { $0.refusals = 0 }
        #expect(bench.until(7) { bench.light == .green } != nil)
        #expect(bench.card.now.driver == CardState.Driver(name: "Hall", channels: 4))
    }

    // MARK: - The network

    @Test("Everything that stands in the way in the network, one reason at a time", arguments: [
        NetworkProblem.noInterface, .noAddress, .wiFi, .portTaken, .notPermitted(65), .system(12),
    ])
    func networkProblems(_ problem: NetworkProblem) {
        let bench = Bench()
        bench.run(20)
        bench.network.change { $0.problem = problem }
        bench.run(1)
        #expect(bench.light == .orange(.network(problem)) && bench.card.isOpen && !bench.report.isSending)
        bench.run(300)
        #expect(bench.light == .orange(.network(problem)))
        // Usually the sender goes on by itself. Only what it may be stuck in is worth beginning anew.
        let isStuck = [.portTaken, .system(12)].contains(problem)
        #expect(bench.network.now.outlets == (isStuck ? 5 : 1), "\(bench.network.now.outlets)")
        #expect(bench.network.now.open.count == 1)
        bench.network.change { $0.problem = nil }
        #expect(bench.until(14) { bench.light == .green } != nil)
    }

    @Test("Somebody else is at one of our addresses. When he has gone, it begins by itself")
    func addressTaken() {
        let bench = Bench(.test(channels: 16))
        let other = address("192.0.2.77")
        bench.network.change { $0.taken = [address("239.69.10.2"): other] }
        bench.run(120)
        // The first stream goes out all the same.
        #expect(bench.light == .orange(.addressTaken(by: other)) && bench.report.isSending)
        bench.network.change { $0.taken = [:] }
        #expect(bench.until(13) { bench.light == .green } != nil && bench.network.now.outlets == 1)
        #expect(bench.report.descriptions.count == 2)
    }

    @Test("Several reasons: the one that somebody can do something about, and the card first")
    func oneReason() {
        let bench = Bench()
        bench.card.change { $0.isLoaded = false }
        bench.network.change { $0.problem = .noAddress }
        bench.run(5)
        // The card may still come by itself, the cable not.
        #expect(bench.light == .orange(.network(.noAddress)))
        bench.run(20)
        #expect(bench.light == .orange(.cardNotLoaded))
    }

    // MARK: - Changes

    @Test("Another setup: the old streams end, the new ones begin, and never both")
    func changesSetup() {
        let bench = Bench()
        bench.run(20)
        for channels in [8, 64, 4, 2] {
            bench.setup = .test(name: "New \(channels)", channels: channels, group: "239.69.20.1")
            bench.mayRename = true
            bench.run(0.25)
            #expect(bench.network.now.open.count == 1)
            #expect(bench.until(16) { bench.light == .green } != nil)
            let card = bench.card.now
            #expect(
                card.openedChannels[.toNetwork] == channels && card.driver.name == "New \(channels)"
                    && card.mistakes == 0
            )
            #expect(bench.report.descriptions.count == (channels + 7) / 8)
        }
        #expect(bench.network.now.outlets == 5)
        bench.setup = nil
        bench.run(1)
        #expect(bench.network.now.open.isEmpty && !bench.card.isOpen && bench.light == .orange(.notSetUp))
    }

    @Test("The network counts where the setup says, also if it only listens") func interfaces() {
        let bench = Bench()
        bench.run(1)
        #expect(bench.desk.now.interfaces == ["en7"])
        bench.setup?.sends = false
        bench.run(1)
        bench.setup?.sendDelay = 50
        bench.run(1)
        #expect(bench.desk.now.interfaces == ["en7"])
        bench.setup?.interface = "en8"
        bench.run(1)
        bench.setup = nil
        bench.run(1)
        #expect(bench.desk.now.interfaces == ["en7", "en8", nil])
    }

    @Test("Nobody has answered yet: nothing goes out, but everybody can see that programs play") func asks() {
        let bench = Bench()
        bench.desk.move(to: PretendedDesk.new)
        bench.run(60)
        #expect(bench.light == .orange(.unknownNetwork) && bench.report.place == .asking(PretendedDesk.new))
        #expect(!bench.report.isSending && bench.report.descriptions.isEmpty && bench.versions.isEmpty)
        #expect(bench.card.isOpen)
        // From the answer on it is as always, with twelve seconds in which it only listens.
        bench.desk.answer(sends: true)
        bench.run(1)
        #expect(bench.light == .orange(.checkingAddress))
        bench.run(13)
        #expect(bench.light == .green && bench.report.isSending && bench.network.now.outlets == 1)
        // Into another network: it stops at once, and asks again.
        bench.desk.move(to: PretendedDesk.withoutRouter)
        bench.run(0.5)
        #expect(!bench.report.isSending && bench.light == .orange(.unknownNetwork))
        // Back at home nobody has to be asked.
        bench.desk.move(to: PretendedDesk.home)
        bench.run(14)
        #expect(bench.light == .green && bench.report.isSending)
    }

    @Test("Not here: no light, nobody takes the sound, and what comes in plays on") func refused() throws {
        let bench = Bench()
        bench.desk.move(to: PretendedDesk.new)
        bench.desk.answer(sends: false)
        bench.run(5)
        #expect(bench.light == .off && !bench.card.isOpen && !bench.report.isSending)
        #expect(bench.card.now.questions == 0)
        try bench.incoming.add(found("A", "239.69.40.1"), bench.setup!)
        bench.network.announce("A", "239.69.40.1")
        bench.run(5)
        #expect(bench.light == .green && bench.card.hasOpenInputs && !bench.card.isOpen)
        #expect(bench.report.incoming.map(\.state) == [.playing])
        bench.desk.answer(sends: true)
        bench.run(15)
        #expect(bench.light == .green && bench.report.isSending && bench.card.isOpen)
        #expect(bench.card.now.mistakes == 0)
    }

    @Test("Nobody knows yet where we are: it waits, and a moment of that is no alarm") func recognises() {
        let bench = Bench()
        bench.desk.change { $0.isRecognising = true }
        bench.run(5)
        #expect(bench.light == .orange(.recognisingNetwork) && Reason.recognisingNetwork.isWaiting)
        #expect(!Reason.unknownNetwork.isWaiting)
        bench.desk.change { $0.isRecognising = false }
        bench.run(14)
        #expect(bench.light == .green)
        let before = bench.lights.count
        bench.desk.change { $0.isRecognising = true }
        bench.run(1)
        #expect(bench.lights.count == before)
        bench.run(2)
        #expect(bench.light == .orange(.recognisingNetwork))
    }

    @Test("The cable is in, but there is no address: it waits, and then says why. For both halves the same")
    func noAddress() throws {
        let bench = Bench()
        try bench.incoming.add(found("A", "239.69.40.1"), bench.setup!)
        bench.network.announce("A", "239.69.40.1")
        // The sender and the receiver only see that there is no address.
        bench.network.change { $0.problem = .noAddress }
        bench.desk.change { $0.isRecognising = true }
        bench.run(5)
        #expect(bench.light == .orange(.recognisingNetwork) && !bench.report.lacksAddress)
        #expect(bench.report.incoming.map(\.state) == [.checking])
        bench.desk.change { $0.lacksAddress = true }
        bench.run(1)
        #expect(bench.light == .orange(.noNetworkAddress) && !Reason.noNetworkAddress.isWaiting)
        #expect(bench.report.incoming.map(\.state) == [.noNetworkAddress] && bench.report.lacksAddress)
        // Whoever only listens learns the same.
        bench.setup?.sends = false
        bench.run(3)
        #expect(bench.light == .orange(.noNetworkAddress))
        // Without a cable it is the cable.
        bench.desk.change { ($0.isRecognising, $0.lacksAddress, $0.here) = (false, false, nil) }
        bench.run(3)
        #expect(bench.light == .orange(.network(.noAddress)))
        #expect(bench.report.incoming.map(\.state) == [.network(.noAddress)])
    }

    @Test("Whoever only listens is asked nothing, in no network") func onlyListens() {
        let bench = Bench()
        bench.setup?.sends = false
        bench.desk.move(to: PretendedDesk.new)
        bench.run(5)
        #expect(bench.light == .orange(.nothingChosen) && !bench.desk.now.wantsToSend)
        // From the moment on when somebody wants to send, there is a question.
        bench.setup?.sends = true
        bench.run(1)
        #expect(bench.light == .orange(.unknownNetwork) && bench.desk.now.wantsToSend)
    }

    @Test("One pause counts once, and every lost packet") func gaps() {
        let bench = Bench(.test(channels: 16))
        bench.run(20)
        #expect(bench.report.gaps == OutgoingGaps())
        bench.network.change {
            $0.gaps = SendingGaps(stalls: 2, longestStall: 7_000_000, leftOut: 30, refused: 1)
        }
        bench.run(1)
        let gaps = OutgoingGaps(stalls: 2, longestStall: 7_000_000, leftOut: 60, refused: 2)
        #expect(bench.report.gaps == gaps && gaps.missing == 62)
        bench.setup?.sends = false
        bench.run(1)
        #expect(bench.report.gaps == nil)
    }

    @Test("The computer was asleep: it opens the card again if it is dead")
    func sleeps() {
        let bench = Bench()
        bench.run(20)
        bench.asleep = 8 * 3600 * FrameTime.second
        bench.card.change { $0.isMute = true }
        bench.run(1)
        bench.card.change { $0.isMute = false }
        bench.run(5)
        #expect(bench.light == .green && bench.network.now.outlets == 1)
        #expect(!bench.lights.contains { $0.time > 20 })
    }

    @Test func stops() {
        let bench = Bench()
        bench.run(20)
        bench.worker.stop()
        #expect(bench.network.now.open.isEmpty && !bench.card.isOpen)
    }

    @Test func whoPlays() {
        let bench = Bench()
        bench.run(20)
        let players = [Program(process: 7, bundle: "org.example.player"), Program(process: 9)]
        bench.card.change { $0.programs = players }
        bench.run(1)
        #expect(bench.report.programs == players)
    }

    @Test("Hours in which anything can happen at any time. It always finds its way back", arguments: 1...12)
    func chaos(_ seed: UInt64) {
        var random = SeededRandom(seed)
        let bench = Bench(.test(channels: 16))
        var secondsInTrouble = 0.0
        for _ in 0..<60 {
            for _ in 0..<Int.random(in: 1...5, using: &random) {
                switch Int.random(in: 0..<12, using: &random) {
                case 0: bench.card.change { $0.restart() }
                case 1: bench.card.restart()
                case 2: bench.card.change { $0.failure = 5 }
                case 3: bench.card.change { $0.isMute = true }
                case 4: bench.card.change { $0.driver = CardState.Driver(name: "Other", channels: 32) }
                case 5: bench.card.change { $0.refusals = 7 }
                case 6:
                    bench.network.change {
                        $0.problem = [.noAddress, .noInterface, .system(5)].randomElement()
                    }
                case 7: bench.network.change { $0.taken = [address("239.69.10.2"): 1] }
                case 8: bench.network.loseClock()
                case 9: bench.asleep += 100 * FrameTime.second
                case 10: bench.card.change { $0.permission = .denied }
                default:
                    bench.setup = .test(
                        name: "Name", channels: [2, 8, 16, 64].randomElement(using: &random)!)
                }
                if Bool.random(using: &random) { bench.card.tell() }
                let pause = Double.random(in: 0.25...20, using: &random)
                secondsInTrouble += pause
                bench.run(pause) {
                    let (card, network) = (bench.card.now, bench.network.now)
                    #expect(card.mistakes == 0 && network.open.count == 1)
                    // The light never says that all is well while it is not.
                    if bench.light == .green || bench.light == .yellow {
                        #expect(network.problem == nil && bench.report.isSending)
                    }
                }
            }
            bench.card.change { content in
                (content.isLoaded, content.failure, content.isMute, content.refusals) = (true, nil, false, 0)
                content.permission = .granted
            }
            bench.network.change { ($0.problem, $0.taken, $0.clock) = (nil, [:], PretendedNetwork.clock) }
            // At most the pause between two attempts, and once listening.
            #expect(bench.until(20) { bench.light == .green && bench.card.isOpen } != nil, "\(bench.light)")
        }
        #expect(secondsInTrouble > 600 && bench.seconds > 900)
    }
}
