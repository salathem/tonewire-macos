// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// The whole way in real time: a card that does not exist, the real engine with its thread, real packets over
/// the loopback interface. One after the other, so that they do not disturb each other.
@Suite(.serialized) struct EngineTests {
    /// All that belongs to a test, and that must end with it.
    private final class Stage {
        let folder = TestFolder()
        let network = LoopbackNetwork()
        let card = PretendedCard()
        let engine: Engine
        let thread: CardThread
        private(set) var listeners: [Listener] = []

        init(channels: Int, hasClock: Bool = true) throws {
            if hasClock { network.startClock() }
            let setup = Setup.test(channels: channels, group: LoopbackNetwork.group(1), port: network.port)
            try folder.store.save(setup)
            card.change { $0.driver = CardState.Driver(name: setup.name, channels: channels) }
            engine = Engine(folder.store, Worker.Parts(card: card, openOutlet: network.open))
            thread = CardThread(card, channels: channels)
        }

        func listen(_ number: Int, _ port: UInt16? = nil) -> Listener {
            listen(to: address(LoopbackNetwork.group(number)), port ?? network.port)
        }
        func listenToAnnouncements() -> Listener { listen(to: 0xEFFF_FFFF, network.announcementPort) }
        private func listen(to group: UInt32, _ port: UInt16) -> Listener {
            let new = Listener(group, port)
            listeners.append(new)
            return new
        }

        func end() {
            engine.stop()
            thread.stop()
            network.close()
            listeners.forEach { $0.stop() }
        }
    }

    /// Without giving away the thread. `false`: it took too long.
    private func until(_ seconds: Double = 10, _ isTrue: () -> Bool) -> Bool {
        let end = HostClock.now + Int64(seconds * 1e9)
        while !isTrue() {
            if HostClock.now > end { return false }
            usleep(5000)
        }
        return true
    }

    /// Every channel of these packets has its own value, and nothing else.
    private func isRight(_ listener: Listener, first: Int, channels: Int) -> Bool {
        (0..<channels).allSatisfy { channel in
            let samples = listener.samples(of: channel, channels)
            return !samples.isEmpty
                && samples.allSatisfy { abs($0 - CardThread.value(first + channel)) < 1e-5 }
        }
    }

    @Test(
        "From the card to the packets: 16 channels in two streams, each in its place, in network time"
    )
    func wholeWay() throws {
        let stage = try Stage(channels: 16)
        defer { stage.end() }
        let (one, two) = (stage.listen(1), stage.listen(2))
        let told = stage.listenToAnnouncements()
        #expect(stage.engine.setup?.channels == 16 && !stage.engine.hasLostSetup)
        stage.engine.start()
        #expect(until { stage.engine.report.light == .green && one.count > 0 && two.count > 0 })
        #expect(until { stage.engine.report.isSounding })
        // If this computer is busy, there may be a pause. Then the next second counts.
        #expect(until(20) {
            one.forget(); two.forget()
            usleep(1_000_000)
            return isRight(one, first: 0, channels: 8) && isRight(two, first: 8, channels: 8)
        })
        // Both streams stay together.
        let (first, second) = (Set(one.timestamps), Set(two.timestamps))
        #expect(first.intersection(second).count > 800 && one.all.allSatisfy { $0.count == 12 + 48 * 8 * 3 })
        // It names the clock two seconds later.
        #expect(until(15) { stage.engine.report.descriptions.allSatisfy { $0.contains("ts-refclk:ptp=") } })
        let descriptions = stage.engine.report.descriptions
        #expect(descriptions.count == 2 && descriptions[0].contains("s=Stage 1–8\r\n"))
        #expect(descriptions[1].contains("c=IN IP4 \(LoopbackNetwork.group(2))/1"))
        #expect(until { told.all.contains { String(decoding: $0, as: UTF8.self).contains(descriptions[1]) } })
        let levels = stage.engine.takeLevels()
        #expect(
            levels.count == 16
                && levels.indices.allSatisfy { abs(Double(levels[$0]) - CardThread.value($0)) < 1e-6 })
        // What it has announced is stored, so that the next one is always newer.
        #expect(until { stage.folder.store.lastVersion > 3_900_000_000 })
        stage.engine.stop()
        // It has said goodbye, and nothing more comes.
        let goodbyes = told.all.filter { $0[0] == 0x24 }
        #expect(goodbyes.count >= 2 && !stage.card.isOpen)
        usleep(100_000)
        one.forget()
        usleep(200_000)
        #expect(one.count == 0)
    }

    @Test("The card goes and comes back. The stream goes on all the time, first silent, then with sound")
    func cardGoesAndComes() throws {
        let stage = try Stage(channels: 2)
        defer { stage.end() }
        let one = stage.listen(1)
        stage.engine.start()
        #expect(
            until {
                stage.engine.report.light == .green && isRight(one, first: 0, channels: 0) && one.count > 0
            })
        for round in 0..<3 {
            #expect(until(20) {
                one.forget()
                usleep(300_000)
                return isRight(one, first: 0, channels: 2)
            }, "round \(round)")
            // Once with a message, once without, and once the whole audio system.
            if round == 2 { stage.card.restart() } else {
                stage.card.change { ($0.isLoaded, $0.isBroken) = (false, true) }
            }
            if round == 0 { stage.card.tell() }
            usleep(500_000)
            one.forget()
            usleep(300_000)
            let silence = one.samples(of: 0, 2)
            #expect(one.count > 200 && silence.allSatisfy { $0 == 0 }, "round \(round)")
            stage.card.change { $0.isLoaded = true }
            if round == 0 { stage.card.tell() }
        }
        #expect(until { stage.engine.report.light == .green } && stage.card.now.mistakes == 0)
        let sound = one.samples(of: 1, 2)
        let steepest = zip(sound, sound.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
        #expect(steepest <= CardThread.value(1) * 1.6 / 240)
    }

    @Test("The cable is out, comes back in another network, and the network clock stops and starts again")
    func networkGoesAndComes() throws {
        let stage = try Stage(channels: 2, hasClock: false)
        defer { stage.end() }
        let (one, told) = (stage.listen(1), stage.listenToAnnouncements())
        stage.engine.start()
        #expect(until { stage.engine.report.light == .yellow && one.count > 0 })
        stage.network.startClock()
        #expect(until { stage.engine.report.light == .green })

        stage.network.unplugCable()
        #expect(
            until { stage.engine.report.light == .orange(.network(.noAddress)) }
                && !stage.engine.report.isSending)
        one.forget()
        usleep(300_000)
        #expect(one.count == 0)
        stage.network.plugIn()
        #expect(until { stage.engine.report.light == .green && one.count > 0 })

        // The adapter was in another computer, and now everything has another address.
        stage.network.unplugAdapter()
        #expect(until { stage.engine.report.light == .orange(.network(.noInterface)) })
        told.forget()
        stage.network.plugIn(address("192.0.2.20"))
        #expect(until { stage.engine.report.light == .green })
        #expect(
            until(15) {
                told.all.contains { String(decoding: $0, as: UTF8.self).contains("IN IP4 192.0.2.20") }
            })

        stage.network.stopClock()
        #expect(until(20) { stage.engine.report.light == .yellow } && stage.engine.report.isSending)
        stage.network.startClock()
        #expect(until { stage.engine.report.light == .green })
        #expect(stage.card.now.openings == 1)
    }

    @Test("Another setup while it runs, the same one again, and one that cannot be used")
    func changesSetup() throws {
        let stage = try Stage(channels: 2)
        defer { stage.end() }
        let (one, five) = (stage.listen(1), stage.listen(5))
        stage.engine.start()
        #expect(until { stage.engine.report.light == .green && one.count > 0 })
        // The same again: nothing at all happens.
        try stage.engine.change(to: try #require(stage.engine.setup))
        usleep(600_000)
        #expect(stage.engine.report.light == .green && stage.card.now.openings == 1)

        var new = try #require(stage.engine.setup)
        (new.name, new.firstGroup) = ("Hall", address(LoopbackNetwork.group(5)))
        try stage.engine.change(to: new)
        #expect(stage.engine.report.setup == new && !stage.engine.report.isSending)
        #expect(until { stage.engine.report.light == .green && five.count > 0 })
        one.forget()
        usleep(200_000)
        #expect(one.count == 0 && stage.card.now.driver.name == "Hall")
        // Once, and never again, also not after a restart of the app.
        #expect(until { !stage.folder.store.hasNewName } && stage.card.now.names == 1)
        #expect(stage.folder.store.load() == .setup(new))

        new.name = " "
        #expect(throws: SetupStore.Failure.self) { try stage.engine.change(to: new) }
        #expect(stage.engine.setup?.name == "Hall" && stage.engine.report.light == .green)
    }

    @Test("Nobody has set it up yet. As soon as somebody does, it sends")
    func firstTime() throws {
        let stage = try Stage(channels: 2)
        defer { stage.end() }
        let one = stage.listen(1)
        let setup = try #require(stage.engine.setup)
        stage.card.change { $0.driver.name = "Tonewire" }
        let folder = TestFolder()
        try folder.write("broken")
        let engine = Engine(folder.store, Worker.Parts(card: stage.card, openOutlet: stage.network.open))
        defer { engine.stop() }
        #expect(engine.setup == nil && engine.hasLostSetup)
        engine.start()
        usleep(500_000)
        #expect(engine.report.light == .orange(.notSetUp) && one.count == 0 && engine.takeLevels().isEmpty)
        #expect(engine.report.cardName == "Tonewire")
        // The card is only installed later. Its name is not forgotten, whoever is running then.
        stage.card.change { $0.isLoaded = false }
        try engine.change(to: setup)
        #expect(folder.store.hasNewName && Engine(folder.store, Worker.Parts(
            card: stage.card, openOutlet: stage.network.open)).setup == setup)
        stage.card.change { $0.isLoaded = true }
        #expect(until { engine.report.light == .green && one.count > 0 })
        #expect(until { !folder.store.hasNewName } && stage.card.now.driver.name == setup.name)
    }

    @Test("The audio system hangs. The report says so, the streams go on, and it can still be ended")
    func audioSystemHangs() throws {
        let stage = try Stage(channels: 2)
        defer {
            stage.card.change { $0.hangs = false }
            stage.end()
        }
        let (one, told) = (stage.listen(1), stage.listenToAnnouncements())
        stage.engine.start()
        #expect(until { stage.engine.report.light == .green && one.count > 0 })
        stage.card.change { $0.hangs = true }
        #expect(until(15) { stage.engine.report.light == .orange(.audioSystemHangs) })
        one.forget()
        usleep(200_000)
        #expect(one.count > 100)
        let began = HostClock.now
        stage.engine.stop()
        #expect(HostClock.now - began < 3 * FrameTime.second)
        #expect(told.all.contains { $0[0] == 0x24 })
        one.forget()
        usleep(200_000)
        #expect(one.count == 0)
    }
}
