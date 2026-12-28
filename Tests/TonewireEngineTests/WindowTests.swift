// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Testing
import TonewireAudio
import TonewireCore
import TonewireNet
@testable import TonewireApp
@testable import TonewireEngine

/// What the two halves of the window show, without a window.
@MainActor @Suite struct FieldTests {
    private func report(
        _ light: Light = .green, channels: Int = 8, sends: Bool = true, _ incoming: Incoming = Incoming(),
        _ states: [IncomingState] = []
    ) -> Report {
        var setup = Setup.test(channels: channels)
        setup.sends = sends
        var report = Report(light: light, setup: setup)
        (report.isSending, report.cardName) = (sends, "Hall")
        report.incoming = zip(incoming.streams, states).map { IncomingReport(stream: $0, state: $1) }
        return report
    }

    private func incoming(_ channels: Int..., on card: Int = 8) throws -> Incoming {
        var incoming = Incoming()
        for (i, count) in channels.enumerated() {
            try incoming.add(found("S\(i)", "239.69.40.\(i + 1)", channels: count), .test(channels: card))
        }
        return incoming
    }

    private func sending(_ report: Report, seen: Seen = Seen(), hasEverPlayed: Bool = true) -> FieldContent {
        .sending(report, seen: seen, hasEverPlayed: hasEverPlayed)
    }

    @Test("The sizes are those that both programs share") func sizes() {
        for (channels, width) in [(2, 428.0), (8, 428), (16, 764), (32, 764), (64, 764)] {
            #expect(Look.windowWidth(channels) == width)
        }
        #expect(Look.pageWidth == 428 && Look.barWidth(8) == 165)
    }

    @Test("One row up to eight channels, then rows of sixteen", arguments: [
        (2, [1...2]), (4, [1...4]), (8, [1...8]), (16, [1...16]), (32, [1...16, 17...32]),
        (64, [1...16, 17...32, 33...48, 49...64]),
    ])
    func rows(_ pair: (channels: Int, rows: [ClosedRange<Int>])) {
        let field = sending(report(channels: pair.channels))
        #expect(field.rows == pair.rows)
        #expect(field.bars.count == max(1, pair.channels / 8) && field.bars.allSatisfy { $0.health == .fine })
        // Every channel lies under exactly one stream.
        #expect(
            (1...pair.channels).allSatisfy { field.bar(on: $0) != nil }
                && field.bar(on: pair.channels + 1) == nil)
    }

    @Test("Green: it runs. Yellow: nobody has to do anything. Orange: somebody has to") func lamps() {
        #expect(sending(report(.green)).lamp == .green)
        // A clock of its own is no reason to worry anybody.
        #expect(sending(report(.yellow)).lamp == .green && sending(report(.yellow)).reason == nil)
        for reason in [Reason.preparing, .checkingAddress] {
            let field = sending(report(.orange(reason)))
            #expect(field.lamp == .yellow && field.reason != nil && field.bars[0].health == .waiting)
        }
        for reason in [
            Reason.cardNotInstalled, .microphoneDenied, .addressTaken(by: 1), .network(.noAddress),
        ] {
            let field = sending(report(.orange(reason)))
            #expect(field.lamp == .orange && field.reason != nil && field.bars[0].health == .problem)
        }
        #expect(Light.green.menuSymbol == Light.yellow.menuSymbol)
        #expect(Set([Light.green, .orange(.preparing), .orange(.cardNotLoaded)].map(\.menuSymbol)).count == 3)
    }

    @Test("It only listens: the left half is pale, says so, and offers to turn it on") func off() {
        let field = sending(report(sends: false))
        #expect(field.isOff && field.lamp == .off && field.reason == "sendingIsOff")
        #expect(
            field.bars.map(\.kind) == [.turnOn] && field.bars[0].channels == 1...8 && field.bar(on: 1) == nil)
        // It is as wide as one row, also if there are more.
        #expect(sending(report(channels: 64, sends: false)).bars[0].channels == 1...16)
    }

    @Test("A new network: it asks in place of both lines, and the streams wait") func question() {
        var asking = report(.orange(.unknownNetwork))
        asking.place = .asking(PretendedDesk.new)
        let field = sending(asking, hasEverPlayed: false)
        #expect(field.lamp == .orange && field.question == "askTitle" && !field.isOff)
        #expect(
            field.bars.map(\.kind) == [.own(0)] && field.bars[0].health == .off && field.bar(on: 8) != nil)
        // Without a card nothing helps, so that comes first.
        asking.light = .orange(.cardNotInstalled)
        #expect(sending(asking).question == nil && sending(asking).reason == "cardNotInstalledTitle")
        // It is only just looking where it is.
        asking = report(.orange(.recognisingNetwork))
        asking.place = .recognising
        #expect(sending(asking).lamp == .yellow && sending(asking).question == nil)
        #expect(sending(asking).reason == "recognisingTitle")
        #expect(Light.orange(.unknownNetwork).menuSymbol == Light.orange(.cardNotLoaded).menuSymbol)
    }

    @Test("Not here: pale and without a question, and one can change that") func refused() throws {
        for channels in [8, 64] {
            var refused = report(.off, channels: channels)
            refused.place = .refused(PretendedDesk.new)
            let field = sending(refused)
            #expect(
                field.isOff && field.lamp == .off && field.reason == "refusedHere" && field.question == nil)
            #expect(field.bars.map(\.kind) == [.allowHere] && field.bars[0].channels == 1...min(channels, 16))
        }
        #expect(Light.off.menuSymbol == Light.green.menuSymbol && !Light.off.isFine)
        // The other half does not care.
        let incoming = try incoming(2)
        var both = report(.green, incoming, [.playing])
        both.place = .refused(PretendedDesk.new)
        #expect(sending(both).isOff)
        let field = FieldContent.receiving(both, incoming, seen: Seen(), isUnreadable: false)
        #expect(field.lamp == .green)
    }

    @Test("Until somebody has played for the first time, it says how. After that never again")
    func firstHint() {
        #expect(sending(report(), hasEverPlayed: false).reason == "chooseOutput")
        #expect(sending(report(), hasEverPlayed: false).lamp == .green)
        #expect(sending(report()).reason == nil)
        // Something that is in the way comes first.
        #expect(sending(report(.orange(.cardNotLoaded)), hasEverPlayed: false).reason == "cardNotLoadedTitle")
    }

    @Test("A number is orange until somebody has looked, and a missing one is no zero") func counts() throws {
        var report = report()
        #expect(sending(report).counts.map(\.isNew) == [false, false])
        report.gaps = OutgoingGaps(stalls: 2, leftOut: 0)
        #expect(sending(report).counts.map(\.isNew) == [true, false])
        #expect(sending(report, seen: Seen(stalls: 2)).counts.map(\.isNew) == [false, false])
        report.gaps?.stalls = 3
        #expect(sending(report, seen: Seen(stalls: 2)).counts.map(\.isNew) == [true, false])

        let incoming = try incoming(2, 2)
        var other = self.report(.green, incoming, [.playing, .playing])
        (other.incoming[0].late, other.incoming[1].lost) = (3, 4)
        func isNew(_ seen: Seen) -> [Bool] {
            FieldContent.receiving(other, incoming, seen: seen, isUnreadable: false).counts.map(\.isNew)
        }
        #expect(isNew(Seen()) == [true, true])
        // Whoever has only looked at the first stream has not seen the numbers of the second one.
        #expect(isNew(Seen(late: [0: 3], lost: [0: 0])) == [false, true])
        #expect(isNew(Seen(late: [0: 3], lost: [1: 4])) == [false, false])
    }

    @Test("What comes in: the first problem gives the reason, and the light") func receiving() throws {
        let incoming = try incoming(2, 1, 2)
        func field(_ states: IncomingState...) -> FieldContent {
            .receiving(report(.green, incoming, states), incoming, seen: Seen(), isUnreadable: false)
        }
        let fine = field(.playing, .silent, .playing)
        #expect(
            fine.lamp == .green && fine.reason == nil
                && fine.bars.map(\.health) == [.fine, .fine, .fine, .fine])
        #expect(fine.bars.map(\.channels) == [1...2, 3...3, 4...5, 6...8] && fine.bars.last?.kind == .add)
        #expect(field(.playing, .checking, .playing).lamp == .yellow)
        let wrong = field(.playing, .missing, .checking)
        #expect(
            wrong.lamp == .orange && wrong.reason == "S1: incomingMissing" && wrong.bars[1].health == .problem
        )
        let nothing = FieldContent.receiving(report(), Incoming(), seen: Seen(), isUnreadable: false)
        #expect(
            nothing.lamp == .off && nothing.bars.map(\.channels) == [1...8] && nothing.bars[0].kind == .add)
        let lost = FieldContent.receiving(report(), Incoming(), seen: Seen(), isUnreadable: true)
        #expect(lost.lamp == .orange && lost.reason == "incomingLost")
    }

    @Test("The place for the next stream: the first free inputs, up to the end of the row") func freePlaces()
        throws
    {
        #expect(FieldContent.freePlaces(try incoming(8), 8) == nil)
        #expect(FieldContent.freePlaces(try incoming(8, on: 64), 64) == 9...16)
        #expect(FieldContent.freePlaces(try incoming(8, 8, on: 64), 64) == 17...32)
        var gap = try incoming(2, 2, 2)
        gap.remove(1)
        #expect(FieldContent.freePlaces(gap, 8) == 3...4)
        // Nobody could take a ninth one.
        #expect(FieldContent.freePlaces(try incoming(1, 1, 1, 1, 1, 1, 1, 1, on: 64), 64) == nil)
        // A stream that goes on in the next row, and one that the card has no room for any more.
        let wide = try incoming(8, 4, 8, on: 32)
        let field = FieldContent.receiving(
            report(.green, channels: 16, wide, [.playing, .playing, .tooFewInputs(4)]), wide, seen: Seen(),
            isUnreadable: false)
        #expect(field.bars.map(\.channels) == [1...8, 9...12, 13...16])
    }
}

/// What opens and closes above the window.
@MainActor @Suite struct DetailTests {
    private func model() throws -> (AppModel, TestFolder) {
        let folder = TestFolder()
        let setup = Setup.test(channels: 32)
        try folder.store.save(setup)
        var incoming = Incoming()
        for i in 1...3 { try incoming.add(found("S\(i)", "239.69.40.\(i)", channels: 7), setup) }
        try folder.store.save(incoming)
        let memory = PretendedMemory()
        memory.hasAskedAboutLogin = true
        let engine = Engine(store: folder.store, card: PretendedCard(), network: PretendedNetwork())
        return (AppModel(engine, login: PretendedLogin(), memory: memory, findInterfaces: { [] }), folder)
    }

    @Test("Whoever clicks once more on the same one closes it, no matter when macOS says that it has closed")
    func again() throws {
        let (model, folder) = try model()
        defer { withExtendedLifetime(folder) {} }
        let (one, other) = (Detail.side(.sending), Detail.side(.receiving))
        var (click, now) = (Mouse.Click.other, 100.0)
        model.takeClick = { click }
        model.time = { now }
        /// The mouse goes down now, and comes up after so many seconds. `closes`: after so many macOS says
        /// that the popover has closed because of that. `nil`: only after the click.
        func press(_ detail: Detail, for seconds: Double, closes: Double? = nil) {
            let (down, open) = (now, model.details)
            click = .mouse(down: down)
            if let closes, let open {
                now = down + closes
                model.dismiss(open)
            }
            now = down + seconds
            model.open(detail)
            if closes == nil, let open { model.dismiss(open) }
            now += 1
        }
        for (seconds, closes) in [(0.0, nil), (0.001, 0.0005), (0.1, 0.1), (0.1, nil), (5, 0.01), (5, 5)] {
            for i in 1...20 {
                press(one, for: seconds, closes: closes)
                #expect(model.details == (i % 2 == 1 ? one : nil), "\(seconds) \(closes ?? -1) \(i)")
            }
            // From one to the other.
            press(one, for: seconds, closes: closes)
            press(other, for: seconds, closes: closes)
            #expect(model.details == other)
            press(other, for: seconds, closes: closes)
            #expect(model.details == nil)
            // Closed with the escape key or a click elsewhere, a moment before the mouse goes down again.
            press(one, for: seconds, closes: closes)
            model.dismiss(one)
            now += 0.001
            press(one, for: seconds, closes: closes)
            #expect(model.details == one)
            model.details = nil
        }
        // With the keyboard or a screen reader there is no mouse that could have closed it.
        click = .other
        for i in 1...6 {
            model.open(one)
            #expect(model.details == (i % 2 == 1 ? one : nil))
        }
        model.open(one)
        model.dismiss(one)
        model.open(one)
        #expect(model.details == one)
    }

    @Test("A stream that goes on in the next row: it opens where somebody has clicked") func rows() throws {
        let (model, folder) = try model()
        defer { withExtendedLifetime(folder) {} }
        // The third one lies on 15 to 21, so it is in both rows.
        #expect(model.receiving.bars.first { $0.kind == .incoming(2) }?.channels == 15...21)
        model.click(.incoming(2), at: 17)
        #expect(model.details == .stream(.incoming(2), at: 17))
        // From somewhere else, for example from the reason: where it begins.
        model.click(.incoming(2))
        #expect(model.details == .stream(.incoming(2), at: 15))
        model.click(.own(3))
        #expect(model.details == .stream(.own(3), at: 25))
        // There is none.
        model.click(.incoming(7))
        #expect(model.details == .stream(.own(3), at: 25))
    }
}

/// Whose clock counts, and where it goes.
@MainActor private final class DeskStage {
    let folder = TestFolder()
    let desk = PretendedDesk()
    let memory = PretendedMemory()
    let network = PretendedNetwork()
    let card = PretendedCard()
    let model: AppModel

    init(_ setup: Setup? = .test(), device: String? = nil, at place: KnownNetwork? = nil) throws {
        if let setup { try folder.store.save(setup) }
        if let place { desk.move(to: place) }
        (memory.hasAskedAboutLogin, memory.clockDevice) = (true, device)
        network.change { $0.listensFor = 0 }
        let engine = Engine(store: folder.store, card: card, network: network, desk: desk)
        model = AppModel(engine, login: PretendedLogin(), memory: memory, desk: desk, findInterfaces: { [] })
    }

    /// The setup with this change, and then «Done».
    func set(_ change: (AppModel) -> Void) {
        model.beginChange()
        change(model)
        model.apply()
        model.look(after: 0)
    }

    /// What somebody has answered with «Done», once the engine has looked at it.
    var answer: Bool? {
        desk.work(at: 0)
        return desk.networks.first { $0.id == desk.now.here }?.sends
    }
}

@MainActor @Suite struct ClockTests {
    @Test("Both are off to begin with, and only whoever says «Done» changes something")
    func changing() throws {
        let stage = try DeskStage()
        let (model, desk, memory) = (stage.model, stage.desk, stage.memory)
        #expect(desk.followed == nil && !desk.isGiving)
        model.beginChange()
        #expect(model.clockDevice == nil && !model.givesClock && model.clockDevices.map(\.id) == ["two"])
        (model.clockDevice, model.givesClock) = ("two", true)
        model.cancelChange()
        #expect(desk.followed == nil && !desk.isGiving && memory.clockDevice == nil)
        stage.set { ($0.clockDevice, $0.givesClock) = ("two", true) }
        #expect(desk.followed == "two" && desk.isGiving && model.notice == nil && model.page == .status)
        #expect(memory.clockDevice == "two" && memory.clockDeviceName == "Audio interface")
        // Somebody changes something else, while the device is unplugged. It keeps its name.
        desk.change { $0.devices = [] }
        model.beginChange()
        #expect(model.clockDevice == "two" && model.givesClock)
        #expect(model.missingClockDevice == "Audio interface")
        model.apply()
        #expect(desk.followed == "two" && memory.clockDeviceName == "Audio interface")
        stage.set { ($0.clockDevice, $0.givesClock) = (nil, false) }
        #expect(desk.followed == nil && !desk.isGiving && memory.clockDevice == nil)
        #expect(try DeskStage(device: "two").desk.followed == "two")
    }

    @Test("No network, or one without a router: it says so") func networks() throws {
        let stage = try DeskStage()
        let (model, desk) = (stage.model, stage.desk)
        desk.change { $0.here = nil }
        stage.set { $0.givesClock = true }
        #expect(model.notice == .clockNotGiven && !desk.isGiving)
        model.notice = nil
        desk.move(to: PretendedDesk.withoutRouter)
        model.beginChange()
        #expect(!model.hasNoRouter)
        model.givesClock = true
        #expect(model.hasNoRouter)
        // Nobody knows yet how it is at the other interface.
        model.draft.interface = "en9"
        #expect(!model.hasNoRouter)
    }

    @Test("What somebody has chosen shows as soon as he says «Done», also one after the other")
    func atOnce() throws {
        let stage = try DeskStage()
        stage.desk.change { content in
            (content.hasOther, content.isMeasuring) = (false, true)
            content.devices = ["one", "two", "three"].map { SoundDevice(id: $0, name: $0) }
        }
        for device in ["one", "two", "three", "one", nil, "two"] as [String?] {
            stage.set { $0.clockDevice = device }
            #expect(stage.desk.followed == device && stage.memory.clockDevice == device)
            #expect(stage.model.clockLine.text == (device == nil ? "clockOwn" : "clockMeasures"))
            stage.model.beginChange()
            #expect(stage.model.clockDevice == device)
            stage.model.cancelChange()
        }
        // The list comes anew while somebody chooses. What he has chosen stays.
        stage.model.beginChange()
        stage.model.clockDevice = "three"
        stage.desk.change { $0.devices.removeLast() }
        stage.model.look(after: 1)
        stage.desk.change { $0.devices.append(SoundDevice(id: "three", name: "three")) }
        stage.model.look(after: 1)
        stage.model.apply()
        #expect(stage.desk.followed == "three" && stage.memory.clockDeviceName == "three")
    }

    @Test("Numbers that are measured do not touch the page for the setup") func calmPage() {
        var (one, other) = (Report(light: .green, setup: .test()), Report(light: .yellow, setup: .test()))
        (one.outgoingDelay, other.outgoingDelay) = (1, 2)
        (one.gaps, other.isSounding) = (OutgoingGaps(stalls: 3), true)
        #expect(one != other && SetupFacts(one) == SetupFacts(other))
        other.hasCard = false
        #expect(SetupFacts(one) != SetupFacts(other))
    }

    @Test("Only the name of the device gets shorter, whatever it is called") func onlyTheName() {
        let place = NamedText.place
        for name in ["Interface", "Clock", "from", " · ", "%@", ""] {
            let line = NamedText(name, in: "Clock: from \(place) · goes into the network")
            #expect(line.before == "Clock: from " && line.name == name)
            #expect(line.after == " · goes into the network")
            #expect(line.text == "Clock: from \(name) · goes into the network")
        }
        // Without a device nothing gets shorter.
        let line = NamedText("Interface", in: "Clock: from the network")
        #expect(line.text == "Clock: from the network" && line.name.isEmpty && line.after.isEmpty)
    }

    @Test("What the line in the window says") func line() throws {
        let stage = try DeskStage(device: "two")
        let (model, desk) = (stage.model, stage.desk)
        func says(_ change: (inout PretendedDesk.Content) -> Void) -> String {
            desk.change(change)
            model.look(after: 1)
            return model.clockLine.text
        }
        #expect(model.clockLine.text == "clockNetwork")
        // As long as another one counts, nobody has to know that ours is missing.
        #expect(says { $0.devices = [] } == "clockNetwork")
        #expect(says { $0.hasOther = false } == "clockOwn · clockDeviceMissing")
        #expect(says { $0.devices = [SoundDevice(id: "two", name: "")] } == "clockFrom")
        // Somebody has just chosen it. That it takes a while must not look as if nothing had happened.
        #expect(says { $0.isMeasuring = true } == "clockMeasures")
        #expect(says { $0.isMeasuring = false } == "clockFrom")
        #expect(says { $0.networks[0].givesClock = true } == "clockFrom · clockIsGiven")
        #expect(says { $0.followed = nil } == "clockOwn · clockIsGiven")
        // Nobody has allowed yet that anything goes out here.
        let notAllowed = says { ($0.wantsToSend, $0.networks[0].sends) = (true, nil) }
        #expect(notAllowed == "clockOwn · clockIsNotGiven")
        #expect(says { $0.networks[0].givesClock = false } == "clockOwn")
    }
}

/// Whether sound may go out in this network: the question, the settings and the list.
@MainActor @Suite struct NetworkTests {
    private func shows(_ stage: DeskStage) -> Bool {
        stage.model.beginChange()
        return !stage.model.draft.onlyListens
    }

    @Test("The switch shows how it is here. Whoever does not touch it changes nothing, in no network")
    func theSwitch() throws {
        #expect(shows(try DeskStage()))
        for answer in [nil, false] as [Bool?] {
            let stage = try DeskStage(at: PretendedDesk.new)
            if let answer { stage.desk.answer(sends: answer) }
            #expect(!shows(stage) && stage.model.isOnlySilentHere)
            // Only the delay.
            stage.set { $0.draft.receiveDelay = 30 }
            #expect(stage.model.engine.setup?.receiveDelay == 30 && stage.model.engine.setup?.sends == true)
            #expect(stage.answer == answer)
            // Another interface: he sees that nothing goes out, so that is no answer for the next network
            // either.
            stage.set { $0.draft.interface = "en8" }
            #expect(stage.model.engine.setup?.interface == "en8" && stage.answer == answer)
        }
        // Nobody knows where we are. Then only the setup counts.
        let stage = try DeskStage(at: PretendedDesk.new)
        stage.desk.change { $0.isRecognising = true }
        #expect(shows(stage) && !stage.model.isOnlySilentHere)
    }

    @Test("Whoever turns it on there means this network, also after a no") func turnsOn() throws {
        for before in [nil, false] as [Bool?] {
            let stage = try DeskStage(at: PretendedDesk.new)
            if let before { stage.desk.answer(sends: before) }
            stage.set { $0.draft.onlyListens = false }
            #expect(stage.answer == true && stage.model.engine.setup?.sends == true)
        }
        // It was off everywhere.
        var setup = Setup.test()
        setup.sends = false
        let stage = try DeskStage(setup, at: PretendedDesk.new)
        #expect(!shows(stage) && !stage.model.isOnlySilentHere)
        stage.set { $0.draft.onlyListens = false }
        #expect(stage.answer == true && stage.model.engine.setup?.sends == true)
        // Whoever turns it off means everywhere, and no answer is lost.
        stage.set { $0.draft.onlyListens = true }
        #expect(stage.answer == true && stage.model.engine.setup?.sends == false)
    }

    @Test("Another interface is an answer for a new network, but no yes out of a no") func anotherInterface()
        throws
    {
        for (before, after) in [(nil, true), (false, false), (true, true)] as [(Bool?, Bool?)] {
            let stage = try DeskStage()
            stage.model.beginChange()
            stage.model.draft.interface = "en8"
            stage.model.apply()
            // The cable there is in another network.
            stage.desk.move(to: PretendedDesk.new)
            stage.desk.change { content in
                let i = content.networks.firstIndex { $0.id == "new" }!
                content.networks[i].sends = before
            }
            #expect(stage.answer == after, "\(String(describing: before))")
        }
    }

    @Test("Whoever sets it up for the first time is not asked twice") func firstSetup() throws {
        for listens in [false, true] {
            let stage = try DeskStage(nil, at: PretendedDesk.new)
            #expect(stage.model.page == .setup(isFirst: true) && !stage.model.draft.onlyListens)
            stage.model.draft.interface = "en7"
            stage.model.draft.onlyListens = listens
            stage.model.finish()
            #expect(stage.answer == (listens ? nil : true) && stage.model.engine.setup?.sends == !listens)
        }
    }

    @Test("The buttons, and the same from the details") func buttons() throws {
        let stage = try DeskStage(at: PretendedDesk.new)
        stage.model.engine.start()
        defer { stage.model.engine.stop() }
        func until(_ isTrue: () -> Bool) -> Bool {
            let end = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < end {
                stage.model.look(after: 0)
                if isTrue() { return true }
                usleep(10_000)
            }
            return false
        }
        #expect(until { stage.model.sending.question != nil })
        stage.model.open(.side(.sending))
        stage.model.answer(sends: false)
        #expect(
            stage.model.details == nil && until { stage.model.sending.isOff && stage.model.isRefusedHere })
        // This only shows more. Nobody sends by mistake.
        stage.model.click(.allowHere)
        #expect(stage.model.details == .side(.sending) && stage.desk.now.answers == [false])
        stage.model.answer(sends: true)
        #expect(until { stage.model.report.isSending && stage.model.sending.question == nil })
        stage.desk.change { $0.failsToStore = true }
        #expect(until { stage.model.notice == .notSaved })
    }

    @Test("All networks: the one where we are first, and only «Done» changes something")
    func list() throws {
        let stage = try DeskStage(at: PretendedDesk.new)
        let (model, desk) = (stage.model, stage.desk)
        desk.know(PretendedDesk.many)
        model.beginChange()
        model.draft.name = "Hall"
        model.beginNetworks()
        #expect(model.page == .networks && model.networkDrafts.map(\.id) == ["new", "home", "a", "b", "c"])
        #expect(model.comesFromMore)
        #expect(model.networkDrafts.map(\.isHere) == [true, false, false, false, false])
        #expect(model.networkDrafts.map(\.choice) == [.unanswered, .sends, .sends, .silent, .unanswered])
        let before = desk.networks
        model.networkDrafts[1].choice = .forgotten
        model.cancelNetworks()
        #expect(desk.networks == before && model.page == .setup(isFirst: false) && model.draft.name == "Hall")
        #expect(model.draft.onlyListens)

        model.beginNetworks()
        for (i, choice) in [(0, NetworkDraft.Choice.sends), (1, .silent), (2, .forgotten)] {
            model.networkDrafts[i].choice = choice
        }
        // One that nobody has seen on the page.
        desk.know([KnownNetwork(id: "d", hasRouter: true, range: "192.0.2.128/25", lastSeen: 5)])
        model.finishNetworks()
        #expect(model.page == .setup(isFirst: false) && model.notice == nil && model.draft.name == "Hall")
        #expect(desk.networks.map(\.id) == ["home", "new", "b", "c", "d"])
        #expect(desk.networks.map(\.sends) == [false, true, false, nil, nil])
        // What somebody has decided there shows in the switch at once.
        #expect(!model.draft.onlyListens)
        model.apply()
        #expect(stage.answer == true)
    }

    @Test("Nothing would go out here any more, and somebody hears that: it asks first") func ends() throws {
        let stage = try DeskStage()
        let model = stage.model
        model.engine.start()
        defer { model.engine.stop() }
        let end = ContinuousClock.now + .seconds(10)
        while !model.report.isSending, ContinuousClock.now < end { model.look(after: 0) }
        #expect(model.report.isSending)
        for choice in [NetworkDraft.Choice.silent, .forgotten] {
            model.beginNetworks()
            model.networkDrafts[0].choice = choice
            model.finishNetworks()
            // Nobody plays anything, so nobody has to be asked.
            #expect(model.notice == nil && stage.desk.networks[0].sends == (choice == .silent ? false : nil))
            stage.desk.answer(sends: true)
        }
        stage.card.change { $0.programs = [Program(process: 7, bundle: "com.example.program")] }
        while model.report.programs.isEmpty || !model.report.isSending, ContinuousClock.now < end {
            model.look(after: 0)
        }
        model.beginNetworks()
        model.networkDrafts[0].choice = .silent
        model.finishNetworks()
        #expect(
            model.notice == .endsSending && model.page == .networks && stage.desk.networks[0].sends == true)
        model.applyNetworks()
        #expect(model.notice == nil && stage.desk.networks[0].sends == false)
    }
}

/// Listening to a single channel, without any sound.
@MainActor @Suite struct ListenTests {
    @MainActor private final class Stage {
        let folder = TestFolder()
        let (card, network, cue) = (PretendedCard(), PretendedNetwork(), PretendedCue())
        let memory = PretendedMemory()
        let engine: Engine
        let model: AppModel

        init(_ device: String? = nil, volume: Double? = nil) throws {
            let setup = Setup.test(channels: 16)
            try folder.store.save(setup)
            var incoming = Incoming()
            try incoming.add(found("A", "239.69.40.1", channels: 2), setup)
            try incoming.add(found("B", "239.69.40.2", channels: 8), setup)
            incoming.remove(0)
            try folder.store.save(incoming)
            engine = Engine(store: folder.store, card: card, network: network)
            (memory.hasAskedAboutLogin, memory.cueDevice, memory.cueVolume) = (true, device, volume)
            model = AppModel(
                engine, login: PretendedLogin(), memory: memory, cue: cue, findInterfaces: { [] })
        }
    }

    @Test("Heard as long as somebody presses, and the right channel") func pressing() throws {
        let stage = try Stage("one")
        let (model, cue) = (stage.model, stage.cue)
        #expect(cue.chosen == "one" && model.canHear && cue.status == .silent)
        model.press(.receiving, 5)
        #expect(cue.now.pressed?.source == .received)
        #expect(cue.now.pressed?.channel == NetworkChannel(slot: 1, channel: 2) && model.heard?.channel == 5)
        let signs = cue.now.signs
        for _ in 0..<5 { model.look(after: 1 / 15) }
        #expect(cue.now.signs == signs + 5)
        // Another one, before the first one was let go. Letting go of the first one changes nothing then.
        model.press(.sending, 10)
        #expect(
            cue.now.pressed?.channel == NetworkChannel(slot: 1, channel: 1)
                && cue.now.pressed?.source == .sent)
        model.letGo(.receiving, 5)
        #expect(cue.status == .playing)
        model.letGo(.sending, 10)
        #expect(cue.status == .silent && model.heard == nil && cue.now.releases == 1)
        for _ in 0..<5 { model.look(after: 1 / 15) }
        #expect(cue.now.signs == signs + 6)
        // There is no stream on the first inputs.
        model.press(.receiving, 1)
        #expect(model.heard == nil && cue.status == .silent)
    }

    @Test("Other pages, and the window that goes away: silent at once") func goesAway() throws {
        let stage = try Stage("one")
        for goAway in [stage.model.releaseCue, stage.model.beginChange, stage.model.beginChoice] {
            stage.model.press(.sending, 1)
            #expect(stage.cue.status == .playing)
            goAway()
            #expect(stage.cue.status == .silent && stage.model.heard == nil)
        }
    }

    @Test("Another output begins quietly, and all of it is remembered") func choosing() throws {
        let stage = try Stage("one", volume: -6)
        let (model, cue) = (stage.model, stage.cue)
        #expect(cue.volume == -6 && model.cueVolume == -6)
        model.cueVolume = -10
        #expect(cue.volume == -10 && stage.memory.cueVolume == -10)
        model.press(.sending, 1)
        model.cueDevice = "two"
        #expect(cue.chosen == "two" && cue.volume == -20 && model.cueVolume == -20 && model.heard == nil)
        #expect(stage.memory.cueDevice == "two" && stage.memory.cueDeviceName == "Audio interface")
        #expect(stage.memory.cueVolume == -20)
        model.cueDevice = nil
        #expect(!model.canHear && cue.status == .noDevice && stage.memory.cueDevice == nil)
    }

    @Test("It says what is heard only once it is heard, and to wait only if that takes long")
    func waiting() throws {
        let stage = try Stage("one")
        let (model, cue) = (stage.model, stage.cue)
        // Nothing goes out yet, so nothing will come.
        cue.change { $0.failure = .waiting }
        model.press(.sending, 1)
        for _ in 0..<20 { model.look(after: 1 / 15) }
        #expect(model.cueState == nil && model.heard != nil && model.cueProblem == nil)
        model.letGo(.sending, 1)

        stage.network.change { $0.listensFor = 0 }
        stage.engine.start()
        defer { stage.engine.stop() }
        let end = ContinuousClock.now + .seconds(10)
        while !model.report.isSending, ContinuousClock.now < end { model.look(after: 0) }
        #expect(model.report.isSending)
        model.press(.sending, 1)
        model.look(after: 0.1)
        model.look(after: 0.1)
        #expect(model.cueState == nil)
        model.look(after: 0.11)
        #expect(model.cueState == .waiting)
        cue.change { $0.failure = nil }
        model.look(after: 0.01)
        #expect(model.cueState == .playing && cue.now.signs > 3)
        model.letGo(.sending, 1)
        #expect(model.cueState == nil)
    }

    @Test("Nothing is chosen, or it does not work: it says so") func problems() throws {
        let stage = try Stage()
        let (model, cue) = (stage.model, stage.cue)
        model.press(.sending, 1)
        #expect(model.cueProblem == "listenChooseFirst" && model.heard == nil && cue.now.presses == 0)
        // Long enough to read it, but not for ever.
        for _ in 0..<4 { model.look(after: 1) }
        #expect(model.cueProblem != nil)
        for _ in 0..<2 { model.look(after: 1) }
        #expect(model.cueProblem == nil)
        model.press(.sending, 1)
        model.cueDevice = "one"
        #expect(model.cueProblem == nil)
        for (failure, text) in [(CueStatus.taken, "cueTaken"), (.failed(-7), "cueFails"), (nil, nil)] {
            cue.change { $0.failure = failure }
            model.press(.sending, 1)
            model.look(after: 0)
            #expect(model.cueProblem == text)
            model.letGo(.sending, 1)
            model.look(after: 0)
            #expect(model.cueProblem == text)
            for _ in 0..<6 { model.look(after: 1) }
            #expect(model.cueProblem == nil)
        }
        // It was unplugged. It stays chosen, and nothing else takes its place.
        cue.change { $0.devices.removeFirst() }
        model.press(.sending, 1)
        for _ in 0..<10 { model.look(after: 0.25) }
        #expect(
            model.cueProblem == "cueMissing" && model.cueDevice == "one"
                && model.cueDevices.map(\.id) == ["two"])
    }
}

/// The icon in the menu bar, and the window that it shows. **No test shows either of them:** both would be
/// on the screen of whoever runs the tests.
@MainActor @Suite struct IconTests {
    private func event(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 0)
    }

    @Test("A click shows the window, and only the other button the menu") func meaning() {
        #expect(StatusIcon.meaning(of: event(.leftMouseUp)) == .window)
        // Whoever holds something else than the control key wants the window too.
        #expect(StatusIcon.meaning(of: event(.leftMouseUp, [.command, .shift])) == .window)
        #expect(StatusIcon.meaning(of: event(.leftMouseUp, .control)) == .menu)
        #expect(StatusIcon.meaning(of: event(.rightMouseDown)) == .menu)
        // With a screen reader there is no event of the mouse.
        #expect(StatusIcon.meaning(of: nil) == .window)
    }

    /// Knows how a window would be, but never is on any screen.
    private final class PretendedWindow: NSWindow {
        enum State: CaseIterable { case closed, covered, inTheDock, inFront }
        var state = State.closed
        /// It was brought to the front although macOS may not want that.
        var isForced = false

        init() {
            super.init(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
            isReleasedWhenClosed = false
        }
        override var isMiniaturized: Bool { state == .inTheDock }
        override func deminiaturize(_: Any?) { state = .covered }
        // From the Dock it does not come by itself.
        override func makeKeyAndOrderFront(_: Any?) { if state != .inTheDock { state = .inFront } }
        override func orderFrontRegardless() {
            if state != .inTheDock { (state, isForced) = (.inFront, true) }
        }
    }

    @Test("Wherever the window is, one time is enough. If it is in front, it stays") func present() {
        for state in PretendedWindow.State.allCases {
            for _ in 0..<20 {
                let window = PretendedWindow()
                window.state = state
                var calls = 0
                window.present { calls += 1 }
                #expect(window.state == .inFront && window.isForced && calls == 1, "\(state)")
                #expect(window.collectionBehavior.contains(.moveToActiveSpace))
                window.present { calls += 1 }
                #expect(window.state == .inFront)
            }
        }
    }
}
