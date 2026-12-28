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
        firstTime(folder)
        manyChannels(folder)
        onlyListening(folder)
        settings(folder)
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
            let (before, drawn) = (clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID), LevelView.drawn)
            run(5)
            let used = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - before) / 5e9 * 100
            let percent = used.formatted(.number.precision(.fractionLength(1)))
            let count = (LevelView.drawn - drawn) / 5
            print("\(channels) channels: \(percent) % of a core, \(count) drawings per second")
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
        hand.expect(Words.greenTitle.text)
        hand.expect("239.69.7.1, ")
        hand.check(
            hand.model.engine.setup.map { [$0.sendDelay, $0.receiveDelay] } == [5, 20],
            "The delays were not taken")
        hand.wait("The delay is not the one that was chosen") {
            $0.report.outgoingDelay.map { ($0 + 500_000) / 1_000_000 } == 5
        }
        hand.expect(Words.delayIs.with(AppModel.milliseconds(hand.model.report.outgoingDelay ?? 0)))
        hand.expect(Words.delayRemark.text)
        hand.press(Words.copyDescription.text)
        hand.check(
            hand.stage.pasteboard.string(forType: .string)?.contains("c=IN IP4 239.69.7.1/1") == true,
            "The description was not copied")
        hand.expect(Words.incomingNone.text)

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
        hand.expect("Monitor mix")
        hand.expect(AppModel.inputs(3...3))
        hand.expect("239.69.50.1")
        hand.wait("The stream does not play") { $0.report.incoming.first?.state == .playing }
        hand.wait("The missing one is not missing") { $0.report.incoming.last?.state == .missing }
        hand.expect(Words.incomingMissing.text)
        hand.picture("status")

        // This stream gets a delay of its own, and then again the one of all others.
        let slot = hand.model.report.incoming[0].stream.slot
        func delay() -> Int? { hand.model.engine.incoming.streams.first { $0.slot == slot }?.delay }
        let (change, field) = (Words.delayChange.with("Monitor mix"), Words.delayOf.with("Monitor mix"))
        hand.press(change)
        hand.type("200", into: field)
        hand.check(delay() == nil, "It changes while somebody is still typing")
        hand.finishTyping()
        hand.check(delay() == 200, "The stream has no delay of its own")
        hand.picture("delay")
        hand.press(Words.delayLikeAll.text)
        hand.check(delay() == nil, "The stream keeps its delay")
        hand.type("2", into: field)
        hand.press(change)
        hand.check(
            delay() == 3 && !hand.isThere(Words.delayLikeAll.text),
            "It was not taken when the line was closed")

        // Somebody is listening to this one, so it asks. To that one nobody can listen.
        hand.press(Words.removeStream.with("Monitor mix"))
        hand.answer(Words.removeTitle.with("Monitor mix"), Words.cancel)
        hand.expect("Monitor mix")
        hand.press(Words.removeStream.with("239.69.50.1"))
        hand.check(hand.model.report.incoming.count == 2, "It was not removed without asking")
        hand.press(Words.removeStream.with("Monitor mix"))
        hand.answer(Words.removeTitle.with("Monitor mix"), Words.removeButton)
        hand.check(hand.model.report.incoming.map(\.stream.name) == ["Click"], "It was not removed")
        // The other one has not moved.
        hand.expect(AppModel.inputs(3...3))
        hand.end()
    }

    private static func manyChannels(_ folder: URL) {
        let hand = Hand(Demo.Stage(.green, channels: 2), folder, "many")
        hand.wait("It does not send") { $0.report.light == .green }
        hand.press(Words.changeSettings.text)
        hand.answer(Words.changeTitle.text, Words.changeButton)
        hand.press(Words.channelCount(64))
        hand.expect(Words.channelsNeedFastNetwork.text)
        hand.press(Words.done.text)
        hand.wait("Not all streams go out") {
            $0.report.light == .green && $0.report.descriptions.count == 8 && $0.bars.count == 64
        }
        hand.expect("239.69.10.1–8, ")
        // Every stream has a text of its own, so this is a menu. It stays closed, because it would open on
        // the screen.
        hand.expect(Words.copyDescription.text)
        hand.check(hand.isMenu(Words.copyDescription.text), "Nobody can choose which one is copied")
        hand.model.copy(hand.model.report.descriptions[1])
        hand.check(
            hand.stage.pasteboard.string(forType: .string)?.contains("s=Stage 9–16") == true,
            "The description of the second stream was not copied")
        hand.picture("status")
        hand.end()
    }

    private static func onlyListening(_ folder: URL) {
        let hand = Hand(
            Demo.Stage(.green, channels: 16, incoming: ["Monitor mix", "Choir"]), folder, "listening")
        hand.wait("It does not send") { $0.report.light == .green && $0.report.isSending }
        hand.press(Words.changeSettings.text)
        hand.answer(Words.changeTitle.text, Words.cancel)
        hand.expect(Words.greenTitle.text)
        hand.press(Words.changeSettings.text)
        hand.answer(Words.changeTitle.text, Words.changeButton)
        hand.press(Words.channelCount(4))
        hand.expect(Words.channelsTooFew.with("Choir", AppModel.inputs(3...10)))
        hand.press(Words.channelCount(16))
        hand.press(Words.onlyListens.text)
        hand.expect(Words.onlyListensHelp.text)
        hand.picture("setup")
        hand.press(Words.done.text)
        hand.wait("It still sends") { $0.report.light == .green && !$0.report.isSending }
        hand.expect(Words.greenListeningTitle.text)
        hand.check(!hand.isThere(Words.copyDescription.text), "Nothing goes out, but it can be copied")
        hand.press(Words.removeStream.with("Choir"))
        hand.answer(Words.removeTitle.with("Choir"), Words.removeButton)
        hand.press(Words.removeStream.with("Monitor mix"))
        hand.answer(Words.removeTitle.with("Monitor mix"), Words.removeButton)
        hand.expect(Words.nothingChosenTitle.text)
        hand.picture("status")
        hand.end()
    }

    /// Whoever cancels changes nothing, and the way into the system settings.
    private static func settings(_ folder: URL) {
        let hand = Hand(Demo.Stage(.microphoneDenied), folder, "settings")
        hand.wait("It does not say what is missing") { $0.report.light == .orange(.microphoneDenied) }
        hand.press(Words.openSystemSettings.text)
        hand.check(
            hand.stage.shown.urls.map(\.absoluteString).last?.hasSuffix("Privacy_Microphone") == true,
            "It shows the wrong page")
        hand.press(Words.changeSettings.text)
        hand.answer(Words.changeTitle.text, Words.changeButton)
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

    static func show(_ model: AppModel) -> HiddenWindow {
        let new = HiddenWindow(
            contentRect: NSRect(origin: place, size: NSSize(width: 420, height: 600)), styleMask: [.titled],
            backing: .buffered, defer: false)
        new.isReleasedWhenClosed = false
        new.contentViewController = NSHostingController(rootView: RootView(model: model))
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
    var model: AppModel { stage.model }

    init(_ stage: Demo.Stage, _ folder: URL, _ name: String) {
        (self.stage, self.folder, self.name) = (stage, folder, name)
        stage.model.engine.start()
        window = HiddenWindow.show(stage.model)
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

    func value(_ words: Words) -> String { field(words.text).stringValue }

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

    /// The question with this title must be there, and then this is the answer.
    func answer(_ title: String, _ words: Words) {
        wait("Nobody asks «\(title)»") { _ in window.question != nil }
        guard let panel = window.question?.panel.contentView else { return }
        func all<T: NSView>(_ view: NSView, _: T.Type) -> [T] {
            ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all($0, T.self) }
        }
        let texts = all(panel, NSTextField.self).map(\.stringValue)
        check(texts.contains(title), "The question is another one: \(texts)")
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
            NSColor.windowBackgroundColor.setFill()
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
