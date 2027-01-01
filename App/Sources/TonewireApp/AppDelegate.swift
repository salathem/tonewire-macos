// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import SwiftUI
import TonewireEngine

/// Lives in the menu bar. The window is only there when somebody wants to see it, and closing it changes
/// nothing.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model: AppModel
    /// `nil`: only a demo, which disturbs nobody.
    private let only: OnlyOne?
    private let showsWindow: Bool
    private var icon: StatusIcon?
    private var window: NSWindow?
    private var about: NSWindow?
    private var isRestarting = false
    private var timer: Timer?
    /// Without it macOS would slow down a program without a window, and let the computer fall asleep.
    private var activity: (any NSObjectProtocol)?
    private var signals: (any DispatchSourceSignal)?
    private var hasEnded = false
    private let mouse = Mouse()
    /// Before the engine stops. Somebody may begin again right after it.
    var leaves: () -> Void = {}
    #if DEMO
    /// Says what it would show, instead of showing anything.
    var says: ((String) -> Void)?
    #endif
    /// Only a demo has another one, so that nobody mistakes it for the real app.
    var iconSymbol: (Light) -> String = \.menuSymbol

    init(_ model: AppModel, only: OnlyOne?, showsWindow: Bool) {
        (self.model, self.only, self.showsWindow) = (model, only, showsWindow)
    }

    func applicationDidFinishLaunching(_: Notification) {
        model.engine.start()
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "Sound goes into the network")
        NSApp.mainMenu = Self.mainMenu()
        mouse.watch()
        model.takeClick = { [mouse] in mouse.takeClick() }
        addIcon()
        only?.listen(
            show: { [weak self] in DispatchQueue.main.async { self?.show() } },
            handOver: { [weak self] in DispatchQueue.main.async { self?.end() } })
        listenToSystem()
        if showsWindow || !model.isSetUp { show() } else { look(every: 1) }
        Task { await model.renewLogin() }
    }

    private func addIcon() {
        #if DEMO
        if let says { return says("begin") }
        #endif
        let menu = NSMenu()
        menu.delegate = self
        icon = StatusIcon(menu, symbol: iconSymbol) { [weak self] in self?.show() }
    }

    // MARK: - Ending

    /// macOS asks this way when it is about to shut down, and when it ends what it has started.
    private func listenToSystem() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.end() } }
        source.resume()
        signals = source
    }

    /// Without asking anybody. macOS takes that as an orderly end, and does not start it again.
    private func end() {
        sayGoodbye()
        exit(0)
    }

    private func sayGoodbye() {
        guard !hasEnded else { return }
        hasEnded = true
        leaves()
        model.engine.stop()
        model.diary?.write("Tonewire ends")
        model.diary?.finish()
        only?.release(hasWindow: window?.isVisible == true)
        #if DEMO
        says?("end")
        #endif
    }

    /// The whole program begins anew. Everything that somebody has set up or answered stays.
    private func restart() {
        guard !isRestarting, !hasEnded else { return }
        isRestarting = true
        Task {
            // Without another one, this one goes on: better than none at all.
            do { try await model.startAgain() } catch {
                model.diary?.write("It could not begin anew")
                return isRestarting = false
            }
            end()
        }
    }

    /// Only asks if somebody would hear it.
    @objc private func askToRestart() {
        model.look(after: 0)
        let sends = model.engine.setup?.sends != false
        let text = sends ? Words.restartText : .restartListeningText
        guard !model.hasSoundToLose || agrees(.restartTitle, text, .restartButton) else { return }
        model.diary?.write("Somebody restarts Tonewire")
        restart()
    }

    /// Turning it on again does no harm, so that asks nobody.
    @objc private func changeAskFirst() {
        guard !model.asksFirst || agrees(.askFirstTitle, .askFirstText, .askFirstOff) else { return }
        model.change(asksFirst: !model.asksFirst)
    }

    /// The other button is the one for the return key: nothing should happen by mistake.
    private func agrees(_ title: Words, _ text: Words, _ button: Words) -> Bool {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (title.text, text.text)
        alert.addButton(withTitle: Words.cancel.text)
        alert.addButton(withTitle: button.text)
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        // Perhaps nobody sits in front of it. So a question must never stop the computer from shutting down.
        let isSystem = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        // As long as something is missing, there is no sound to lose.
        model.look(after: 0)
        guard !isSystem, model.hasSoundToLose else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = Words.quitTitle.text
        let sends = model.engine.setup?.sends != false
        alert.informativeText = (sends ? Words.quitText : .quitListeningText).text
        alert.addButton(withTitle: (sends ? Words.quitStay : .quitStayListening).text)
        alert.addButton(withTitle: Words.quitButton.text)
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_: Notification) { sayGoodbye() }

    // MARK: - The window

    /// Somebody has opened the app once more.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        show()
        return false
    }

    private func show() {
        #if DEMO
        if let says {
            look(every: 1)
            return says("show")
        }
        #endif
        if window == nil {
            let new = NSWindow(contentViewController: NSHostingController(rootView: RootView(model: model)))
            new.title = "Tonewire"
            new.styleMask = [.titled, .closable, .miniaturizable]
            new.titlebarAppearsTransparent = true
            new.backgroundColor = Look.window
            new.isReleasedWhenClosed = false
            new.isRestorable = false
            new.delegate = self
            new.center()
            new.setFrameAutosaveName("Tonewire")
            window = new
        }
        look(every: 1 / 15)
        window?.present()
    }

    func windowWillClose(_: Notification) {
        model.releaseCue()
        model.details = nil
        look(every: 1)
    }

    /// Nobody can hold a button of a window that is not in front.
    func windowDidResignKey(_: Notification) { model.releaseCue() }

    /// Another window covers it, or it is on another desktop. Then nobody sees the bars.
    func windowDidChangeOcclusionState(_: Notification) {
        guard let window, window.isVisible else { return }
        look(every: window.occlusionState.contains(.visible) ? 1 / 15 : 1)
    }

    /// Small, like in every Mac app.
    @objc private func showAbout() {
        if about == nil {
            let new = NSWindow(contentViewController: NSHostingController(rootView: AboutView(model: model)))
            new.title = Words.menuAbout.text
            new.titleVisibility = .hidden
            new.styleMask = [.titled, .closable]
            new.titlebarAppearsTransparent = true
            new.isReleasedWhenClosed = false
            new.isRestorable = false
            new.center()
            about = new
        }
        model.look(after: 0)
        about?.present()
    }

    private func look(every seconds: Double) {
        timer?.invalidate()
        let new = Timer(timeInterval: seconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.look(after: seconds) }
        }
        new.tolerance = seconds / 5
        // Also while a menu is open.
        RunLoop.main.add(new, forMode: .common)
        timer = new
        look(after: seconds)
    }

    private func look(after seconds: Double) {
        model.look(after: seconds)
        icon?.show(model.report.light, Explanation(model.report).title)
    }

    // MARK: - The menus

    func menuNeedsUpdate(_ menu: NSMenu) { fill(menu) }

    func fill(_ menu: NSMenu) {
        func add(_ words: Words, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: words.text, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            return item
        }
        menu.removeAllItems()
        let state = NSMenuItem(title: Explanation(model.engine.report).title, action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())
        _ = add(.menuShow, #selector(showWindow))
        menu.addItem(.separator())
        add(.menuAskFirst, #selector(changeAskFirst)).state = model.asksFirst ? .on : .off
        _ = add(.menuRestart, #selector(askToRestart))
        menu.addItem(.separator())
        _ = add(.menuAbout, #selector(showAbout))
        menu.addItem(
            withTitle: Words.menuQuit.text, action: #selector(NSApplication.terminate), keyEquivalent: "")
    }

    @objc private func showWindow() { show() }

    /// Nobody sees it, because the app is not in the Dock. But without it copying and pasting would not work.
    private static func mainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [(Words, Selector, String)]) {
            let menu = NSMenu(title: title)
            for (words, action, key) in items {
                menu.addItem(withTitle: words.text, action: action, keyEquivalent: key)
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = menu
            main.addItem(item)
        }
        add("Tonewire", [
            (.menuAbout, #selector(showAbout), ""), (.menuQuit, #selector(NSApplication.terminate), "q"),
        ])
        add(Words.menuEdit.text, [
            (.menuUndo, Selector(("undo:")), "z"), (.menuCut, #selector(NSText.cut), "x"),
            (.menuCopy, #selector(NSText.copy(_:)), "c"), (.menuPaste, #selector(NSText.paste), "v"),
            (.menuSelectAll, #selector(NSText.selectAll), "a"),
        ])
        add(Words.menuWindow.text, [(.menuClose, #selector(NSWindow.performClose), "w")])
        return main
    }
}
