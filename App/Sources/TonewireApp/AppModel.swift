// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Observation
import TonewireEngine

/// What the window shows, and what happens when somebody clicks. The engine goes on without it.
@Observable final class AppModel {
    enum Page: Equatable {
        /// `isFirst`: nobody has set it up yet.
        case setup(isFirst: Bool)
        /// Once, after the first setup.
        case loginQuestion
        case status
    }

    /// A question or a message above the page.
    enum Notice: Equatable { case change, notSaved, loginNeedsApproval, loginFailed }

    private(set) var page: Page
    var notice: Notice?
    var draft: SetupDraft
    /// Only on the page for changes.
    var startsAtLogin = false
    private(set) var report: Report
    /// What the bars show, from 0 to 1. They fall slowly, so that an eye can follow.
    private(set) var bars: [Double] = []
    private(set) var programs = ""
    /// The description was just copied.
    private(set) var hasCopied = false

    @ObservationIgnored let engine: Engine
    @ObservationIgnored private let login: any LoginItem
    @ObservationIgnored private let memory: any AppMemory
    @ObservationIgnored private let findInterfaces: @Sendable () -> [WiredInterface]
    @ObservationIgnored private let names = ProgramNames()
    @ObservationIgnored private var isSearching = false

    init(
        _ engine: Engine, login: any LoginItem, memory: any AppMemory,
        findInterfaces: @escaping @Sendable () -> [WiredInterface] = WiredInterface.all
    ) {
        (self.engine, self.login, self.memory, self.findInterfaces) = (engine, login, memory, findInterfaces)
        report = engine.report
        draft = SetupDraft(engine.setup)
        page =
            engine.setup == nil ? .setup(isFirst: true) : memory.hasAskedAboutLogin ? .status : .loginQuestion
    }

    var hasLostSetup: Bool { engine.hasLostSetup }
    var isSetUp: Bool { report.setup != nil }

    // MARK: - Looking

    /// Often while the window is open, otherwise now and then. `seconds`: since the last time.
    func look(after seconds: Double) {
        let new = engine.report
        // Only what is really new: otherwise the whole window would be drawn again every time.
        if new != report { report = new }
        let fall = seconds / 1.5
        let levels = engine.takeLevels()
        let old = bars.count == levels.count ? bars : levels.map { _ in 0 }
        let now = zip(levels, old).map { max(Self.bar($0), $1 - fall, 0) }
        if now != bars { bars = now }
        let playing = names.text(report.programs)
        if playing != programs { programs = playing }
    }

    /// From -60 dB to full level.
    static func bar(_ level: Float) -> Double {
        level > 0 ? min(1, max(0, 1 + 20 * log10(Double(level)) / 60)) : 0
    }

    /// The system takes a while to answer, so nobody waits for it here.
    func searchInterfaces() async {
        guard case .setup = page, !isSearching else { return }
        isSearching = true
        let all = await Task.detached { [findInterfaces] in findInterfaces() }.value
        isSearching = false
        var new = draft
        new.take(all)
        if new != draft { draft = new }
    }

    /// One line about who is playing.
    var activity: String {
        let count = report.programs.count
        if report.isSounding { return (count > 1 ? Words.playsSeveral : .playsOne).with(programs) }
        return count == 0 ? Words.playsNothing.text : Words.playsNothingReady.with(programs)
    }

    /// What a new name does to whoever uses the card. `nil`: nothing.
    var nameWarning: String? {
        guard let card = report.cardName, !draft.cleanName.isEmpty, draft.cleanName != card else {
            return nil
        }
        if !report.programs.isEmpty { return Words.nameInUse.with(programs) }
        return page == .setup(isFirst: false) ? Words.nameChanges.text : nil
    }

    // MARK: - Clicking

    /// The first time, and after every change.
    func finish() {
        guard let setup = draft.setup else { return }
        do { try engine.change(to: setup) } catch {
            notice = .notSaved
            return
        }
        report = engine.report
        let isFirst = page == .setup(isFirst: true)
        page = memory.hasAskedAboutLogin ? .status : .loginQuestion
        if !isFirst { changeLogin() }
    }

    /// First it warns that the sound will pause.
    func askToChange() { notice = .change }

    func beginChange() {
        notice = nil
        draft = SetupDraft(engine.setup)
        startsAtLogin = login.state != .off
        page = .setup(isFirst: false)
    }

    func cancelChange() { page = .status }

    func answerLogin(_ yes: Bool) {
        memory.hasAskedAboutLogin = true
        page = .status
        if yes { turnOnLogin() }
    }

    private func turnOnLogin() {
        do {
            // Before that: macOS may end this program at once.
            memory.registeredVersion = Self.version
            if login.state == .off { try login.turnOn() }
        } catch {
            // It may also be registered and only not allowed yet.
            if login.state != .needsApproval { notice = .loginFailed }
        }
        if login.state == .needsApproval { notice = .loginNeedsApproval }
    }

    private func changeLogin() {
        if startsAtLogin == (login.state != .off) { return }
        if startsAtLogin { return turnOnLogin() }
        Task { do { try await login.turnOff() } catch { notice = .loginFailed } }
    }

    /// Once after every update.
    func renewLogin() async {
        guard login.state == .on, memory.registeredVersion != Self.version else { return }
        memory.registeredVersion = Self.version
        do { try await login.renew() } catch { notice = .loginFailed }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    func openLoginSettings() {
        notice = nil
        login.openSettings()
    }

    func openSettings(_ help: Explanation.Help) {
        let page = switch help {
        case .microphone: "Privacy_Microphone"
        case .localNetwork: "Privacy_LocalNetwork"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// For devices that do not find the stream by themselves.
    func copyDescription(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(report.descriptions.joined(separator: "\r\n"), forType: .string)
        hasCopied = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            hasCopied = false
        }
    }
}
