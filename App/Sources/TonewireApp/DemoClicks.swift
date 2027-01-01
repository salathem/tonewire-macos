// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import AppKit
import SwiftUI
import TonewireEngine

/// Goes through every page like somebody who clicks, and looks at what happens.
///
/// It presses what a screen reader would press, but only in its own window. So it needs no permission. The
/// window is far away from every screen, and nothing of it ever becomes visible: if it did, the program would
/// end at once.
enum DemoClicks {
    static func run(_ folder: URL) -> Never {
        begin()
        // Only when somebody seems to be using it, SwiftUI says what is on a page.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true,
            with: "AXEnhancedUserInterface")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let all: [(name: String, clicks: (URL) -> Void)] = [
            ("firstTime", firstTime),
            ("manyChannels", manyChannels),
            ("onlyListening", onlyListening),
            ("settings", settings),
            ("adapter", adapter),
            ("fewerChannels", fewerChannels),
            ("mouse", mouse),
            ("toggling", toggling),
            ("asking", asking),
        ]
        // Separated by commas, so that several can run at the same time. Without it: all.
        let wanted = ProcessInfo.processInfo.environment["TONEWIRE_CLICKS"]?.split(separator: ",").map(String.init)
        for name in wanted ?? [] where !all.contains(where: { $0.name == name }) {
            print("FAILED: there is no «\(name)»")
            exit(1)
        }
        for one in all where wanted?.contains(one.name) != false { one.clicks(folder) }
        print("ok: every page")
        exit(0)
    }

    private static func begin() {
        setvbuf(stdout, nil, _IOLBF, 0)
        NSApplication.shared.setActivationPolicy(.prohibited)
        watchTheScreen()
    }

    /// Like with an open window: 15 times per second, for five seconds. It only counts what the main thread
    /// does. All the sound is on others.
    static func measureLoad() -> Never {
        begin()
        for channels in [2, 64] {
            let stage = Demo.Stage(.green, channels: channels, incoming: ["Monitor mix", "Click"])
            stage.model.engine.start()
            let window = HiddenWindow.show(stage.model)
            func run(_ seconds: Double) {
                let timer = Timer(timeInterval: 1 / 15, repeats: true) { _ in
                    MainActor.assumeIsolated { stage.model.look(after: 1 / 15) }
                }
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.run(until: .now.addingTimeInterval(seconds))
                timer.invalidate()
            }
            run(3)
            let (before, drawn) = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), LevelView.moved)
            run(5)
            let used = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - before) / 5e9 * 100
            let percent = used.formatted(.number.precision(.fractionLength(1)))
            let count = (LevelView.moved - drawn) / 5
            print("\(channels) channels: \(percent) % of a core, \(count) moves per second")
            window.orderOut(nil)
            stage.model.engine.stop()
        }
        exit(0)
    }

    /// Whoever sits at this computer must not notice anything.
    private static func watchTheScreen() {
        let timer = Timer(timeInterval: 0.005, repeats: true) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible {
                    guard NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
                        continue
                    }
                    print("FAILED: \(type(of: window)) is on the screen")
                    exit(9)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    // MARK: - What somebody does

    /// From the first start until two streams go in and out.
    private static func firstTime(_ folder: URL) {
        let hand = Hand(Demo.Stage(.green, isSetUp: false), folder, "first")
        hand.expect(Words.setupTitle.text)
        hand.expect("Tonewire", in: Words.name)
        hand.type("Hall", into: Words.name)
        hand.press(Words.channelCount(8))
        hand.press(Words.more.text)
        let address = hand.value(Words.address)
        hand.press(Words.addressNew.text)
        hand.check(hand.value(Words.address) != address, "There is no new address")
        hand.type("192.0.2.1", into: Words.address)
        hand.expect(Words.addressWrong.text)
        hand.check(!hand.isEnabled(Words.done.text), "A wrong address can be finished")
        hand.type("239.69.7.1", into: Words.address)
        // Whoever goes straight to the button has not finished typing. It must count all the same.
        hand.expect("10", in: Words.delaySending)
        hand.expect("10", in: Words.delayReceiving)
        hand.type("5", into: Words.delaySending)
        hand.type("20", into: Words.delayReceiving)
        hand.picture("setup")
        hand.press(Words.done.text)
        hand.expect(Words.loginTitle.text)
        hand.picture("login")
        hand.press(Words.loginYes.text)
        hand.check(hand.stage.login.state == .on, "It does not start at login")
        hand.wait("It does not send") { $0.report.light == .green && $0.report.cardName == "Hall" }
        hand.check(
            hand.model.engine.setup.map { [$0.sendDelay, $0.receiveDelay] } == [5, 20],
            "The delays were not taken")
        hand.wait("The delay is not the one that was chosen") { $0.sending.delay == Words.delayIs.with("5") }
        hand.check(
            hand.model.sending.lamp == .green && hand.model.receiving.lamp == .off, "The lights are wrong")
        // Everything about our own stream.
        hand.press(Words.detailsOf.with("Hall"))
        hand.expect("239.69.7.1, ")
        hand.expect(Words.greenTitle.text)
        hand.picture("own-details")
        hand.press(Words.copyDescription.text)
        hand.check(
            hand.stage.pasteboard.string(forType: .string)?.contains("c=IN IP4 239.69.7.1/1") == true,
            "The description was not copied")
        hand.closeDetails()
        hand.check(!hand.isThere("239.69.7.1, "), "The details are still there")
        // What an empty half means.
        hand.press(Words.delayReceiving.text)
        hand.expect(Words.incomingNone.text)
        hand.closeDetails()

        // Two from the list, one of them with a single click each.
        hand.press(Words.addStream.text)
        hand.expect(Words.choiceTitle.text)
        hand.check(!hand.isEnabled("Broadcast"), "96 kHz can be chosen")
        hand.check(!hand.isEnabled("Large stage"), "16 channels can be chosen")
        hand.press("Monitor mix")
        hand.expect("Monitor mix, \(Words.channelCount(2)) · 239.69.40.1, \(AppModel.inputs(1...2))")
        hand.press("Click")
        hand.check(!hand.isEnabled("Choir"), "There is no room for it any more")
        hand.picture("choice")
        // And one by hand: first with a mistake.
        hand.press(Words.byHand.text)
        hand.type("239.69.40.1", into: Words.address)
        hand.press(Words.takeStream.text)
        hand.expect(Words.refusedAlreadyThere.text)
        hand.type("239.69.50.1", into: Words.address)
        hand.press("L16")
        hand.press(Words.takeStream.text)
        hand.check(hand.model.refusal == nil, "It was not taken")
        hand.picture("choice-by-hand")
        hand.press(Words.done.text)
        hand.check(
            hand.model.receiving.bars.map(\.channels) == [1...2, 3...3, 4...5, 6...8],
            "\(hand.model.receiving.bars)")
        hand.expect(Words.detailsOf.with("Monitor mix"))
        hand.wait("The stream does not play") { $0.report.incoming.first?.state == .playing }
        hand.wait("The missing one is not missing") { $0.report.incoming.last?.state == .missing }
        hand.wait("Nobody says why") {
            $0.receiving.lamp == .orange && $0.receiving.reason?.contains(Words.incomingMissing.text) == true
        }
        hand.picture("status")
        // The whole sentence, and from there to the stream.
        hand.press(Words.delayReceiving.text)
        hand.expect("239.69.50.1")
        hand.picture("reason")
        hand.press("239.69.50.1")
        hand.expect(Words.incomingMissing.text)
        // Nobody can listen to this one, so it goes without a question.
        hand.press(Words.removeStream.with("239.69.50.1"))
        hand.check(hand.model.report.incoming.count == 2, "It was not removed without asking")

        // This stream gets a delay of its own, and then again the one of all others.
        let slot = hand.model.report.incoming[0].stream.slot
        func delay() -> Int? { hand.model.engine.incoming.streams.first { $0.slot == slot }?.delay }
        let field = Words.delayOf.with("Monitor mix")
        hand.press(Words.detailsOf.with("Monitor mix"))
        hand.type("200", into: field)
        hand.check(delay() == nil, "It changes while somebody is still typing")
        hand.finishTyping()
        hand.check(delay() == 200, "The stream has no delay of its own")
        hand.picture("incoming-details")
        hand.press(Words.delayLikeAll.text)
        hand.check(delay() == nil, "The stream keeps its delay")
        // Whoever gives up while writing changes nothing.
        hand.type("7", into: field)
        hand.press(.escape)
        hand.check(hand.value(field) == "20" && delay() == nil, "The escape key does not give up")
        hand.type("2", into: field)
        hand.closeDetails()
        hand.check(delay() == 3, "It was not taken when the details were closed")

        // Somebody is listening to this one, so it asks.
        hand.press(Words.detailsOf.with("Monitor mix"))
        hand.press(Words.removeStream.with("Monitor mix"))
        hand.answer(Words.removeTitle.with("Monitor mix"), Words.cancel)
        hand.check(hand.model.report.incoming.count == 2, "It was removed all the same")
        hand.press(Words.detailsOf.with("Monitor mix"))
        hand.press(Words.removeStream.with("Monitor mix"))
        hand.answer(Words.removeTitle.with("Monitor mix"), Words.removeButton)
        hand.check(hand.model.report.incoming.map(\.stream.name) == ["Click"], "It was not removed")
        // The other one has not moved, and the first free ones are in front of it now.
        hand.check(
            hand.model.receiving.bars.map(\.channels) == [1...2, 3...3], "\(hand.model.receiving.bars)")
        hand.end()
    }

    private static func manyChannels(_ folder: URL) {
        let hand = Hand(Demo.Stage(.green, channels: 2), folder, "many")
        hand.wait("It does not send") { $0.report.light == .green }
        hand.press(Words.changeSettings.text)
        hand.press(Words.channelCount(64))
        hand.expect(Words.channelsNeedFastNetwork.text)
        // Cancelled, everything that was entered is still there.
        hand.press(Words.done.text)
        hand.answer(Words.changeTitle.text, Words.cancel, says: Words.changeSeconds.with(15))
        hand.expect(Words.setupChangeTitle.text)
        hand.expect(Words.channelsNeedFastNetwork.text)
        hand.check(hand.model.engine.setup?.channels == 2, "It was changed all the same")
        hand.press(Words.done.text)
        hand.answer(Words.changeTitle.text, Words.changeButton, says: Words.changeSeconds.with(15))
        hand.wait("Not all streams go out") {
            $0.report.light == .green && $0.report.descriptions.count == 8
                && $0.board.levels[.sending]?.count == 64
        }
        hand.press(Words.detailsOf.with("Stage 9–16"))
        hand.expect("239.69.10.2, ")
        hand.press(Words.copyDescription.text)
        hand.check(
            hand.stage.pasteboard.string(forType: .string)?.contains("s=Stage 9–16") == true,
            "The description of the second stream was not copied")
        hand.closeDetails()
        hand.picture("status")
        hand.end()
    }

    private static func onlyListening(_ folder: URL) {
        let hand = Hand(
            Demo.Stage(.green, channels: 16, incoming: ["Monitor mix", "Choir"]), folder, "listening")
        hand.wait("It does not send") { $0.report.light == .green && $0.report.isSending }
        // Whoever changes nothing is not asked anything.
        hand.press(Words.changeSettings.text)
        hand.press(Words.done.text)
        hand.expect(Words.changeSettings.text)
        // Another delay is only a moment.
        hand.press(Words.changeSettings.text)
        hand.press(Words.more.text)
        hand.type("30", into: Words.delayReceiving)
        hand.press(Words.done.text)
        hand.answer(Words.changeTitle.text, Words.changeButton, says: Words.changeMoment.text)
        hand.expect(Words.changeSettings.text)
        hand.press(Words.changeSettings.text)
        hand.press(Words.channelCount(4))
        hand.expect(Words.channelsTooFew.with("Choir", AppModel.inputs(3...10)))
        hand.press(Words.channelCount(16))
        hand.press(Words.onlyListens.text)
        hand.expect(Words.onlyListensHelp.text)
        hand.picture("setup")
        hand.press(Words.done.text)
        hand.wait("It still sends") { $0.report.light == .green && !$0.report.isSending }
        hand.check(
            hand.model.sending.isOff && hand.model.sending.lamp == .off, "The left half does not look off")
        hand.picture("off")
        for name in ["Choir", "Monitor mix"] {
            hand.press(Words.detailsOf.with(name))
            hand.press(Words.removeStream.with(name))
            hand.answer(Words.removeTitle.with(name), Words.removeButton)
        }
        hand.press(Words.delayReceiving.text)
        hand.expect(Words.incomingNone.text)
        hand.closeDetails()
        // And on again. Only whoever says «Done» really sends.
        hand.press(Words.turnSendingOn.text)
        hand.check(
            hand.model.engine.setup?.sends == false && !hand.model.draft.onlyListens, "It sends already")
        hand.press(Words.done.text)
        hand.wait("It does not send") { $0.report.light == .green && $0.report.isSending }
        hand.press(Words.detailsOf.with("Stage 1–8"))
        hand.press(Words.turnSendingOff.text)
        hand.wait("It still sends") { !$0.report.isSending && $0.sending.isOff }
        hand.picture("status")
        hand.end()
    }

    /// With the mouse: whoever clicks on the word, or anywhere on a line, must hit it.
    private static func mouse(_ folder: URL) {
        let hand = Hand(
            Demo.Stage(.green, channels: 8, incoming: ["Monitor mix"], listensWith: "one"), folder, "mouse")
        hand.wait("It does not send") { $0.report.light == .green }
        // Light, title and numbers of both halves, and both kinds of bars.
        for line in [
            Words.delaySending.text, Words.delayReceiving.text, Words.detailsOf.with("Stage"),
            Words.detailsOf.with("Monitor mix"),
        ] {
            for place in Hand.Place.allCases {
                hand.click(line, place)
                hand.check(hand.model.details != nil, "A click on «\(line)» (\(place)) shows nothing")
                hand.closeDetails()
            }
        }
        for (page, line, field) in [
            (Words.changeSettings, Words.more, Words.delaySending.text),
            (Words.addStream, Words.byHand, Words.port.text),
        ] {
            hand.click(page.text, .word)
            for place in Hand.Place.allCases {
                hand.click(line.text, place)
                hand.check(hand.hasField(field), "A click on «\(line.text)» (\(place)) opens nothing")
                hand.click(line.text, place)
                hand.check(!hand.hasField(field), "A click on «\(line.text)» (\(place)) closes nothing")
            }
            if line == .more {
                hand.click(line.text, .word)
                hand.clickArrows(besides: Words.delaySending)
                hand.click(line.text, .word)
                hand.click(Words.cancel.text, .word)
            } else { hand.click(Words.done.text, .word) }
        }
        listening(hand)
        keyboard(hand)
        clock(hand)
        hand.end()
    }

    /// Without a mouse: from one to the next like with the tab key, and the space key is held.
    private static func keyboard(_ hand: Hand) {
        let cue = hand.stage.cue
        hand.model.cueDevice = "one"
        let all =
            (1...8).map { Heard(side: .sending, channel: $0) }
            + (1...2).map { Heard(side: .receiving, channel: $0) }
        var heard: [Heard] = []
        // The rest of the window lies in between, and what it does with the key does not matter here.
        for _ in 0..<40 where heard.count < 2 * all.count {
            hand.goOn()
            hand.send(.space, .keyDown)
            if let now = hand.model.heard {
                heard.append(now)
                hand.send(.space, .keyDown, isRepeat: true)
                hand.check(cue.status == .playing && hand.model.heard == now, "Holding the key ends it")
            }
            hand.send(.space, .keyUp)
            hand.check(hand.model.heard == nil && cue.status == .silent, "It is still heard without the key")
            hand.model.details = nil
            if hand.model.page != .status { hand.model.cancelChange() }
        }
        let first = heard.firstIndex(of: all[0]) ?? 0
        hand.check(
            Array(heard[first...].prefix(all.count)) == all, "Not every channel can be reached: \(heard)")
    }

    /// Both settings for the clock. Only «Done» changes anything.
    private static func clock(_ hand: Hand) {
        let desk = hand.stage.desk
        hand.expect(Words.clockNetwork.text)
        for isDone in [false, true] {
            hand.click(Words.changeSettings.text, .word)
            hand.click(Words.more.text, .word)
            hand.click(Words.clock.text, .empty)
            hand.check(!hand.hasField(Words.delaySending.text), "Both parts are open")
            hand.expect(Words.clockHelp.text)
            hand.model.clockDevice = "two"
            hand.click(Words.clockGive.text, .word)
            hand.check(hand.model.givesClock, "The switch does nothing")
            hand.picture("clock")
            hand.click((isDone ? Words.done : .cancel).text, .word)
            hand.check(
                desk.isGiving == isDone && desk.followed == (isDone ? "two" : nil),
                "The clock is \(desk.isGiving), \(desk.followed ?? "none")")
        }
        // The other clock of the network has gone, so ours counts now.
        desk.loseOther()
        let text = Words.clockFrom.with("Audio interface") + " · " + Words.clockIsGiven.text
        hand.wait("It does not say whose clock it is") { $0.clockLine.text == text }
        hand.expect(text)
    }

    /// A new network: the question, both answers, and the list of all networks. With the mouse, because the
    /// buttons lie on top of a larger one.
    private static func asking(_ folder: URL) {
        let hand = Hand(
            Demo.Stage(.green, channels: 8, incoming: ["Monitor mix"], at: PretendedDesk.withoutRouter),
            folder,
            "asking")
        let desk = hand.stage.desk
        hand.wait("It does not ask") { $0.sending.question == Words.askTitle.text }
        hand.expect(Words.askTitle.text)
        hand.check(
            hand.model.sending.lamp == .orange && !hand.model.report.isSending, "It sends without an answer")
        hand.wait("The levels do not move") { ($0.board.levels[.sending]?.first ?? 0) > 0 }
        hand.picture("question")
        // Everything beside the buttons shows the whole sentence.
        hand.click(Words.delaySending.text, .word)
        hand.expect(Words.askText.text)
        hand.expect(Words.networkNoRouter.text)
        hand.picture("whole-question")
        hand.closeDetails()

        for place in Hand.Place.allCases {
            hand.click(Words.askNo.text, place)
            hand.wait("Not here, but it still asks") { $0.sending.isOff && $0.sending.question == nil }
            hand.check(
                hand.model.details == nil && hand.model.isRefusedHere, "«No» does something else")
            hand.expect(Words.refusedHere.text)
            desk.forgetAnswer()
            hand.wait("It does not ask again") { $0.sending.question != nil }
        }
        hand.click(Words.askNo.text, .word)
        hand.wait("It still asks") { $0.sending.isOff }
        hand.picture("not-here")
        // This leads to the same place, and only the button there really sends.
        hand.click(Words.sendHere.text, .empty)
        hand.expect(Words.refusedText.text)
        hand.check(hand.model.isRefusedHere, "It sends already")
        hand.press(Words.askYes.text)
        hand.wait("It does not send") { $0.report.isSending && $0.sending.lamp == .green }

        // The list, and back without losing anything.
        desk.know(PretendedDesk.many)
        hand.click(Words.changeSettings.text, .word)
        hand.click(Words.more.text, .word)
        hand.type("Hall", into: .name)
        hand.click(Words.networksTitle.text, .empty)
        hand.expect(Words.networkNow.text)
        hand.picture("networks")
        hand.model.networkDrafts[0].choice = .silent
        // Something plays, and it would end here. So it asks.
        hand.press(Words.done.text)
        hand.answer(Words.endsTitle.text, Words.cancel, says: Words.endsText.text)
        hand.expect(Words.networkNow.text)
        hand.check(hand.model.report.isSending, "It has ended although somebody has said no")
        hand.press(Words.done.text)
        hand.answer(Words.endsTitle.text, Words.changeButton)
        hand.check(
            hand.value(.name) == "Hall" && hand.model.draft.onlyListens, "The settings are not as they were")
        hand.expect(Words.onlyListensHere.text)
        // «More» is still open: somebody came from there. The next time it is closed again.
        hand.expect(Words.networksTitle.text)
        hand.press(Words.cancel.text)
        hand.wait("It still sends") { $0.isRefusedHere }
        hand.click(Words.changeSettings.text, .word)
        hand.expect(Words.more.text)
        hand.check(!hand.isThere(Words.networksTitle.text), "«More» is open from the beginning")
        hand.press(Words.cancel.text)
        hand.end()
    }

    /// Whoever clicks on something that is open wants to close it, whenever macOS says that it has closed.
    private static func toggling(_ folder: URL) {
        let hand = Hand(
            Demo.Stage(.green, channels: 8, incoming: ["Monitor mix"]), folder, "toggling", .nowhere)
        hand.wait("It does not send") { $0.report.light == .green }
        let (one, other) = (Words.detailsOf.with("Stage"), Words.detailsOf.with("Monitor mix"))
        func isOpen(_ kind: FieldContent.Bar.Kind?, _ what: String) {
            let expected = kind.map { Detail.stream($0, at: 1) }
            let now = hand.model.details
            hand.check(
                now == expected, "\(what), \(String(describing: hand.closing)): \(String(describing: now))")
        }
        for closing in Hand.Closing.allCases {
            hand.closing = closing
            for i in 1...20 {
                hand.click(one, .word)
                isOpen(i % 2 == 1 ? .own(0) : nil, "Click \(i)")
            }
            hand.click(one, .word)
            hand.escape()
            hand.click(one, .word)
            isOpen(.own(0), "A click after the escape key")
            // It closes, and that is all.
            hand.pressAndLeave(one)
            isOpen(nil, "Pressed and let go elsewhere")
            hand.click(one, .word)
            isOpen(.own(0), "A click after that")
            // The mouse went down long ago, and it has nothing to do with this.
            hand.escape()
            hand.pressAndLeave(one)
            hand.press(one)
            hand.escape()
            hand.click(one, .word)
            isOpen(.own(0), "A click after pressing elsewhere and the escape key")
            hand.click(other, .word)
            isOpen(.incoming(0), "From one to the other")
            hand.click(other, .word)
            isOpen(nil, "The other one once more")
            // With a screen reader. The last event is still that of the mouse.
            for i in 1...6 {
                hand.press(one)
                isOpen(i % 2 == 1 ? .own(0) : nil, "Pressed without a mouse, \(i)")
            }
            hand.press(one)
            hand.escape()
            hand.press(one)
            isOpen(.own(0), "Pressed without a mouse after the escape key")
            hand.escape()
        }
        hand.end()
    }

    /// The headphones: heard exactly as long as somebody presses.
    private static func listening(_ hand: Hand) {
        let (cue, input) = (hand.stage.cue, Words.inputOne.with(2) + ", Monitor mix")
        hand.check(cue.status == .silent && hand.model.canHear, "Nothing is chosen to listen with")
        for place in Hand.Place.allCases {
            hand.hold(input, place)
            hand.check(
                cue.status == .playing && hand.model.heard == Heard(side: .receiving, channel: 2), "Not heard"
            )
            hand.expect(AppModel.text(Heard(side: .receiving, channel: 2)))
            hand.letGo()
            hand.check(cue.status == .silent && hand.model.heard == nil, "It is still heard")
        }
        hand.hold(Words.channelOne.with(8) + ", Stage", .word)
        hand.expect(AppModel.text(Heard(side: .sending, channel: 8)))
        hand.picture("listening")
        // The window goes to the back while somebody still presses.
        hand.model.releaseCue()
        hand.check(cue.status == .silent, "It is heard although the window is not in front")
        hand.letGo()
        // Without a stream there is nothing to hear.
        hand.check(!hand.isThere(Words.inputOne.with(5) + ","), "Somebody can listen to an empty input")
        // Nothing is chosen.
        hand.model.cueDevice = nil
        hand.hold(input, .word)
        hand.expect(Words.listenChooseFirst.text)
        hand.check(cue.status == .noDevice && hand.model.heard == nil, "It plays without an output")
        hand.letGo()
        hand.wait("The hint stays for ever") { $0.cueProblem == nil }
    }

    /// The network adapter is not there. Another one is suggested, and nothing happens until somebody takes it.
    private static func adapter(_ folder: URL) {
        let hand = Hand(Demo.Stage(.noInterface), folder, "adapter")
        hand.wait("It does not say what is missing") { $0.report.missingAdapter != nil }
        hand.expect(Words.adapterMissing.with("Ethernet"))
        hand.wait("It suggests nothing") { $0.adapterChoice == "en11" }
        hand.check(hand.model.engine.setup?.interface == "en7", "It has changed by itself")
        hand.picture("adapter")
        hand.press(Words.adapterTake.text)
        hand.check(hand.model.engine.setup?.interface == "en11", "It does not take the other one")
        hand.check(hand.model.report.missingAdapter == nil, "It still says that it is missing")
        hand.check(hand.model.engine.setup?.name == "Stage", "It has changed something else")
        hand.end()
    }

    /// From 16 channels to 8 and back. Afterwards the window looks like one that has begun with them.
    private static func fewerChannels(_ folder: URL) {
        for (scene, name) in [(PretendedScene.noInterface, "fewer-adapter"), (.green, "fewer")] {
            let other = Hand(Demo.Stage(scene, channels: 8), folder, name + "-fresh")
            other.wait("There is no window") { $0.report.setup?.channels == 8 }
            other.picture("8")
            let size = other.size
            other.end()
            let hand = Hand(Demo.Stage(scene, channels: 16), folder, name)
            hand.wait("There is no window") { $0.report.setup?.channels == 16 }
            hand.picture("16")
            for channels in [8, 16, 8] {
                hand.press(Words.changeSettings.text)
                hand.press(Words.channelCount(channels))
                hand.press(Words.done.text)
                if hand.model.notice != nil { hand.answer(Words.changeTitle.text, Words.changeButton) }
                hand.picture("at-once-\(channels)")
                hand.wait("It has other channels") { $0.report.setup?.channels == channels }
                hand.check(
                    hand.model.sending.channels == channels && hand.model.receiving.channels == channels,
                    "The window still shows the old channels")
                hand.picture("\(channels)")
            }
            hand.check(hand.size == size, "The window is \(hand.size), and a new one is \(size)")
            hand.end()
        }
    }

    /// Whoever cancels changes nothing, and the way into the system settings.
    private static func settings(_ folder: URL) {
        let hand = Hand(Demo.Stage(.microphoneDenied), folder, "settings")
        hand.wait("It does not say what is missing") { $0.report.light == .orange(.microphoneDenied) }
        hand.check(
            hand.model.sending.reason == Words.microphoneDeniedTitle.text, "The reason is not in the window")
        hand.press(Words.delaySending.text)
        hand.expect(Words.microphoneDeniedText.text)
        hand.press(Words.openSystemSettings.text)
        hand.check(
            hand.stage.shown.urls.map(\.absoluteString).last?.hasSuffix("Privacy_Microphone") == true,
            "It shows the wrong page")
        hand.closeDetails()
        hand.press(Words.changeSettings.text)
        hand.type("Other", into: Words.name)
        hand.expect(Words.nameInUse.with(hand.model.programs))
        hand.press(Words.startsAtLogin.text)
        hand.press(Words.cancel.text)
        hand.check(hand.model.engine.setup?.name == "Stage", "It was changed all the same")
        hand.check(hand.stage.login.state == .off, "It starts at login all the same")
        hand.end()
    }
}

// MARK: - The hand

/// A window that nobody can see or click.
private final class HiddenWindow: NSWindow {
    static let place = NSPoint(x: -30_000, y: -30_000)
    /// A question that somebody has to answer. It is never shown: macOS would put it onto the screen.
    private(set) var question: (panel: NSWindow, answer: (NSApplication.ModalResponse) -> Void)?

    static func show(_ model: AppModel, details: DetailsPlace = .inside) -> HiddenWindow {
        let new = HiddenWindow(
            contentRect: NSRect(origin: place, size: NSSize(width: 420, height: 600)), styleMask: [.titled],
            backing: .buffered, defer: false)
        new.isReleasedWhenClosed = false
        new.contentViewController = NSHostingController(
            rootView: RootView(model: model).environment(\.detailsPlace, details))
        new.setFrameOrigin(place)
        new.orderFrontRegardless()
        return new
    }

    override func constrainFrameRect(_ frame: NSRect, to _: NSScreen?) -> NSRect {
        NSRect(origin: Self.place, size: frame.size)
    }

    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)?) {
        question = (sheet, completionHandler ?? { _ in })
    }

    func answer(_ response: NSApplication.ModalResponse) {
        let answer = question?.answer
        question = nil
        answer?(response)
    }
}

/// Finds things by what a screen reader says about them.
private final class Hand {
    let stage: Demo.Stage
    private let window: HiddenWindow
    private let folder: URL
    private let name: String
    private var count = 0
    private let mouse = Mouse()
    var model: AppModel { stage.model }

    init(_ stage: Demo.Stage, _ folder: URL, _ name: String, _ place: DetailsPlace = .inside) {
        (self.stage, self.folder, self.name) = (stage, folder, name)
        stage.model.engine.start()
        window = HiddenWindow.show(stage.model, details: place)
        mouse.watch()
        stage.model.takeClick = { [mouse] in mouse.takeClick() }
        pause()
    }

    func end() {
        window.orderOut(nil)
        model.engine.stop()
        print("ok: \(name)")
    }

    private func fail(_ what: String) -> Never {
        picture("failed")
        print("FAILED in \(name): \(what)\nOn the page: \(elements.map(text).filter { !$0.isEmpty })")
        exit(1)
    }

    func check(_ isTrue: Bool, _ what: String) { if !isTrue { fail(what) } }

    private func pause(_ seconds: Double = 0.15) {
        let end = Date.now.addingTimeInterval(seconds)
        while Date.now < end {
            RunLoop.main.run(until: .now.addingTimeInterval(0.02))
            model.look(after: 0.02)
        }
    }

    func wait(_ what: String, until isTrue: (AppModel) -> Bool) {
        let end = Date.now.addingTimeInterval(10)
        while !isTrue(model) {
            if Date.now > end { fail(what) }
            pause(0.05)
        }
        pause()
    }

    // MARK: Looking

    private func ask(_ element: NSObject, _ question: String) -> Any? {
        let selector = NSSelectorFromString(question)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }

    private var elements: [NSObject] {
        func all(_ element: NSObject, _ depth: Int) -> [NSObject] {
            let children = depth < 20 ? ask(element, "accessibilityChildren") as? [NSObject] ?? [] : []
            return [element] + children.flatMap { all($0, depth + 1) }
        }
        return window.contentView.map { all($0, 0) } ?? []
    }

    private func text(_ element: NSObject) -> String {
        for question in ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"] {
            let answer = ask(element, question)
            let text = answer as? String ?? (answer as? NSAttributedString)?.string ?? ""
            if !text.isEmpty { return text }
        }
        return ""
    }

    private func role(_ element: NSObject) -> String { ask(element, "accessibilityRole") as? String ?? "" }

    private func find(_ text: String, _ roles: [String] = []) -> NSObject? {
        let all = elements.filter { roles.isEmpty || roles.contains(role($0)) }
        return all.first { self.text($0) == text } ?? all.first { self.text($0).hasPrefix(text) }
            ?? all.first { (ask($0, "accessibilityValue") as? String)?.contains(text) == true }
    }

    func isThere(_ text: String) -> Bool { find(text) != nil }

    /// It must be on the page now, or in a moment.
    func expect(_ text: String) { wait("There is no «\(text)»") { _ in isThere(text) } }
    func expect(_ value: String, in field: Words) {
        check(self.value(field) == value, "\(field) is not «\(value)»")
    }

    /// `NSButton`, SwiftUI and AppKit cells all answer this one in the same way.
    func isEnabled(_ text: String) -> Bool {
        guard let button = find(text, Self.buttons) else { fail("There is no button «\(text)»") }
        return button.value(forKey: "accessibilityEnabled") as? Bool ?? true
    }

    func isMenu(_ text: String) -> Bool { find(text, ["AXPopUpButton", "AXMenuButton"]) != nil }

    // MARK: Clicking

    private static let buttons = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXDisclosureTriangle", "AXPopUpButton", "AXMenuButton",
    ]

    func press(_ text: String) {
        wait("There is no button «\(text)»") { _ in find(text, Self.buttons) != nil }
        check(isEnabled(text), "«\(text)» cannot be pressed")
        guard let button = find(text, Self.buttons) else { fail("«\(text)» has gone") }
        // A menu would open on the screen.
        check(!isMenu(text), "«\(text)» is a menu")
        _ = button.perform(NSSelectorFromString("accessibilityPerformPress"))
        pause()
    }

    private func field(_ name: String) -> NSTextField {
        func all(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(all)
        }
        let fields = window.contentView.map(all) ?? []
        guard let field = fields.first(where: { $0.isEditable && $0.accessibilityLabel() == name })
        else { fail("There is no field «\(name)»") }
        return field
    }

    func value(_ words: Words) -> String { value(words.text) }
    func value(_ name: String) -> String { field(name).stringValue }

    /// Like on a keyboard: everything that was there before is replaced.
    func type(_ text: String, into words: Words) { type(text, into: words.text) }
    func type(_ text: String, into name: String) {
        let field = field(name)
        check(window.makeFirstResponder(field), "Nothing can be written there")
        guard let editor = field.currentEditor() as? NSTextView else { fail("There is no cursor") }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        pause()
        check(field.stringValue == text, "«\(text)» was not written")
    }

    /// The return key.
    func finishTyping() {
        guard let editor = window.firstResponder as? NSTextView else { fail("Nobody is typing") }
        editor.insertNewline(nil)
        pause()
    }

    /// What the tab key does in a window that is in front. This one never is.
    func goOn() {
        window.selectNextKeyView(nil)
        pause()
    }

    enum Key: UInt16 {
        case escape = 53, space = 49
        var text: String { self == .escape ? "\u{1B}" : " " }
    }

    func press(_ key: Key) {
        send(key, .keyDown)
        send(key, .keyUp)
    }

    /// Only for this window. Nobody else gets it.
    func send(_ key: Key, _ type: NSEvent.EventType, isRepeat: Bool = false) {
        let event = NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: key.text,
            charactersIgnoringModifiers: key.text, isARepeat: isRepeat, keyCode: key.rawValue)
        if let event { window.sendEvent(event) }
        pause()
    }

    // MARK: With the mouse

    /// Where on a line.
    enum Place: CaseIterable { case word, empty, edge }

    /// Events as the mouse makes them, but only for this window. The real one does not move.
    func click(_ text: String, _ place: Place) {
        wait("There is no button «\(text)»") { _ in find(text, Self.buttons) != nil }
        guard let button = find(text, Self.buttons) else { fail("«\(text)» has gone") }
        let frame = frame(of: button)
        check(frame.height >= 16 && frame.width >= 16, "«\(text)» is too small: \(frame.size)")
        click(at: point(place, in: frame))
    }

    private func point(_ place: Place, in frame: NSRect) -> NSPoint {
        switch place {
        case .word: NSPoint(x: frame.minX + min(12, frame.width / 2), y: frame.midY)
        case .empty: NSPoint(x: frame.maxX - min(12, frame.width / 2), y: frame.midY)
        case .edge: NSPoint(x: frame.minX + 2, y: frame.minY + 2)
        }
    }

    /// With a click beside them.
    func closeDetails() {
        check(model.details != nil, "There are no details")
        clickCorner()
        check(model.details == nil, "A click beside the details does not close them")
    }

    /// Of the window, where nothing else is.
    func clickCorner() {
        let bounds = window.contentView?.bounds ?? .zero
        click(at: NSPoint(x: bounds.maxX - 6, y: bounds.maxY - 6))
    }

    var size: NSSize { window.contentView?.bounds.size ?? .zero }

    private var held: NSPoint?

    /// Presses, and does not let go.
    func hold(_ text: String, _ place: Place) {
        wait("There are no headphones «\(text)»") { _ in find(text, Self.buttons) != nil }
        guard let button = find(text, Self.buttons) else { fail("«\(text)» has gone") }
        let point = point(place, in: frame(of: button))
        held = point
        if let down = event(.leftMouseDown, at: point) { window.sendEvent(down) }
        pause()
    }

    func letGo() {
        if let held, let up = event(.leftMouseUp, at: held) { window.sendEvent(up) }
        held = nil
        pause()
    }

    /// Both arrows of a number, at their outer ends.
    func clickArrows(besides words: Words) {
        func all(_ view: NSView) -> [NSStepper] {
            ((view as? NSStepper).map { [$0] } ?? []) + view.subviews.flatMap(all)
        }
        let line = field(words.text).convert(field(words.text).bounds, to: nil)
        guard let stepper = window.contentView.map(all)?.first(where: { stepper in
            abs(stepper.convert(stepper.bounds, to: nil).midY - line.midY) < 6
        }) else { fail("There are no arrows beside «\(words.text)»") }
        let frame = stepper.convert(stepper.bounds, to: nil)
        check(frame.height >= 26 && frame.width >= 18, "The arrows are too small: \(frame.size)")
        let before = Int(value(words)) ?? 0
        click(at: NSPoint(x: frame.midX, y: frame.maxY - 5))
        check(Int(value(words)) == before + 1, "The upper arrow does not work: \(value(words))")
        click(at: NSPoint(x: frame.midX, y: frame.minY + 5))
        check(Int(value(words)) == before, "The lower arrow does not work: \(value(words))")
    }

    func hasField(_ name: String) -> Bool {
        func all(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(all)
        }
        return window.contentView.map(all)?.contains { $0.isEditable && $0.accessibilityLabel() == name }
            == true
    }

    private func frame(of element: NSObject) -> NSRect {
        let screen = (element.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
        return window.convertFromScreen(screen)
    }

    private func event(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0)
    }

    /// A popover closes by itself when the mouse goes down anywhere else. When it says so is up to macOS.
    enum Closing: CaseIterable { case atOnce, whileDown, afterwards }
    /// `nil`: there is no popover.
    var closing: Closing?

    /// Closes the popover, like macOS does it.
    func escape() {
        let key = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: Mouse.now,
            windowNumber: window.windowNumber, context: nil, characters: Key.escape.text,
            charactersIgnoringModifiers: Key.escape.text, isARepeat: false, keyCode: Key.escape.rawValue)
        if let key { NSApp.postEvent(key, atStart: false) }
        // From now on this is the last event, as it would be.
        _ = NSApp.nextEvent(matching: .keyDown, until: nil, inMode: .default, dequeue: true)
        if let open = model.details { model.dismiss(open) }
        pause()
    }

    /// Presses, and lets go somewhere else. So nothing happens, except that a popover closes.
    func pressAndLeave(_ text: String) {
        guard let button = find(text, Self.buttons) else { fail("There is no button «\(text)»") }
        click(at: point(.word, in: frame(of: button)), until: NSPoint(x: 4, y: 4))
    }

    private func click(at point: NSPoint, until end: NSPoint? = nil) {
        guard let down = event(.leftMouseDown, at: point), let up = event(.leftMouseUp, at: end ?? point)
        else { fail("There is no mouse") }
        var wasOpen: Detail?
        // Both are already there, so nobody can click faster. They take the usual way through the
        // application, because whoever watches the mouse sits there.
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        let both = NSEvent.EventTypeMask([.leftMouseDown, .leftMouseUp])
        while let next = NSApp.nextEvent(matching: both, until: nil, inMode: .default, dequeue: true) {
            let open = next.type == .leftMouseDown ? model.details : nil
            if closing == .atOnce, let open { model.dismiss(open) }
            NSApp.sendEvent(next)
            if closing == .whileDown, let open { model.dismiss(open) }
            if next.type == .leftMouseDown { wasOpen = open }
        }
        if closing == .afterwards, let wasOpen { model.dismiss(wasOpen) }
        pause()
    }

    /// The question with this title must be there, and then this is the answer. `says`: and this is what it
    /// says.
    func answer(_ title: String, _ words: Words, says text: String? = nil) {
        wait("Nobody asks «\(title)»") { _ in window.question != nil }
        guard let panel = window.question?.panel.contentView else { return }
        func all<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all($0, T.self) }
        }
        let texts = all(panel, NSTextField.self).map(\.stringValue)
        check(texts.contains(title), "The question is another one: \(texts)")
        if let text { check(texts.contains(text), "It does not say «\(text)»: \(texts)") }
        guard let button = all(panel, NSButton.self).first(where: { $0.title == words.text })
        else { fail("There is no answer «\(words.text)»") }
        // The buttons of an alert carry their answer.
        window.answer(NSApplication.ModalResponse(button.tag))
        pause()
        check(window.question == nil && model.notice == nil, "The question is still there")
    }

    func picture(_ what: String) {
        guard let view = window.contentView,
            let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return }
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: picture)
            Look.window.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: picture)
        count += 1
        try? picture.representation(using: .png, properties: [:])?
            .write(to: folder.appending(path: "\(name)-\(count)-\(what).png"))
    }
}
#endif
