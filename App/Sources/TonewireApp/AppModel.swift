// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Observation
import TonewireEngine
import TonewireNet

/// What the window shows, and what happens when somebody clicks. The engine goes on without it.
@Observable final class AppModel {
    enum Page: Equatable {
        /// `isFirst`: nobody has set it up yet.
        case setup(isFirst: Bool)
        /// Once, after the first setup.
        case loginQuestion
        case status
        /// The streams in the network, to choose from.
        case choice
    }

    /// A question or a message above the page.
    enum Notice: Equatable {
        case change, notSaved, loginNeedsApproval, loginFailed
        /// Somebody is listening to this one.
        case remove(IncomingStream)
    }

    private(set) var page: Page
    var notice: Notice?
    var draft: SetupDraft
    /// Only on the page for changes.
    var startsAtLogin = false
    private(set) var report: Report
    /// What the bars show. They fall slowly, so that an eye can follow.
    @ObservationIgnored let board = LevelBoard()
    private(set) var programs = ""
    /// The description of this stream was just copied.
    private(set) var copied: String?

    /// The stream in this slot is being given another delay.
    private(set) var editedSlot: Int?

    /// Only on the page to choose from.
    private(set) var choices: [FoundStream] = []
    private(set) var searchProblem: NetworkProblem?
    var streamDraft = StreamDraft()
    /// Why the last stream was not taken.
    private(set) var refusal: Engine.AddFailure?

    @ObservationIgnored let engine: Engine
    @ObservationIgnored private let login: any LoginItem
    @ObservationIgnored private let memory: any AppMemory
    @ObservationIgnored private let findInterfaces: @Sendable () -> [WiredInterface]
    /// What is outside of the app. Whoever only pretends must not change it.
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let show: (URL) -> Void
    @ObservationIgnored private let names = ProgramNames()
    @ObservationIgnored private var isSearching = false
    @ObservationIgnored private var sinceReport = 0.0

    init(
        _ engine: Engine, login: any LoginItem, memory: any AppMemory,
        findInterfaces: @escaping @Sendable () -> [WiredInterface] = WiredInterface.all,
        pasteboard: NSPasteboard = .general, show: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        (self.pasteboard, self.show) = (pasteboard, show)
        (self.engine, self.login, self.memory, self.findInterfaces) = (engine, login, memory, findInterfaces)
        report = engine.report
        draft = SetupDraft(engine.setup)
        page =
            engine.setup == nil ? .setup(isFirst: true) : memory.hasAskedAboutLogin ? .status : .loginQuestion
    }

    var hasLostSetup: Bool { engine.hasLostSetup }
    /// Only as long as nobody has chosen anything new.
    var hasLostIncoming: Bool { engine.hasLostIncoming && report.incoming.isEmpty }
    var isSetUp: Bool { report.setup != nil }
    /// Something works right now that would end with the app.
    var hasSoundToLose: Bool { report.light.isFine || report.incoming.contains { $0.state.isPlaying } }

    // MARK: - Looking

    /// Often while somebody sees the window, otherwise now and then. `seconds`: since the last time. 0: at
    /// once.
    func look(after seconds: Double) {
        var levels = [LevelBoard.Place.outgoing: engine.takeLevels()]
        for (slot, new) in engine.takeIncomingLevels() { levels[.incoming(slot)] = new }
        board.show(levels.reduce(into: [:]) { all, one in
            all[one.key] = Self.fall(board.bars[one.key] ?? [], to: one.value, after: seconds)
        })
        // Nobody reads as fast as the bars move.
        sinceReport += seconds
        guard seconds == 0 || sinceReport >= 0.25 else { return }
        sinceReport = 0
        let new = engine.report
        // Only what is really new: otherwise the whole window would be drawn again every time.
        if new != report { report = new }
        let playing = names.text(report.programs)
        if playing != programs { programs = playing }
        guard page == .choice else { return }
        let (choices, problem) = (engine.choices, engine.searchProblem)
        if choices != self.choices { self.choices = choices }
        if problem != searchProblem { searchProblem = problem }
    }

    var bars: [Double] { board.bars[.outgoing] ?? [] }

    private static func fall(_ bars: [Double], to levels: [Float], after seconds: Double) -> [Double] {
        let old = bars.count == levels.count ? bars : levels.map { _ in 0 }
        return zip(levels, old).map { max(bar($0), $1 - seconds / 1.5, 0) }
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

    /// Streams that would no longer find their inputs with so few channels. `nil`: all of them do.
    var channelWarning: String? {
        guard let last = report.incoming.last?.stream, last.inputs.upperBound > draft.channels else {
            return nil
        }
        return Words.channelsTooFew.with(last.name, Self.inputs(last.inputs))
    }

    /// As a person says it: "Input 3", or "Inputs 3–4".
    static func inputs(_ inputs: ClosedRange<Int>) -> String {
        inputs.count == 1 ? Words.inputOne.with(inputs.lowerBound)
            : Words.inputSeveral.with(inputs.lowerBound, inputs.upperBound)
    }

    /// At least one number for a delay is on the page, so it must be said what it stands for.
    var showsDelay: Bool { report.outgoingDelay != nil || report.incoming.contains { $0.delay != nil } }

    /// From nanoseconds.
    static func milliseconds(_ time: Int64) -> String {
        (Double(time) / 1e6).formatted(.number.precision(.fractionLength(1)))
    }

    /// How a stream is doing: its delay, how much of it was left at least, and what came too late or never.
    static func numbers(_ report: IncomingReport) -> String {
        let none = "–"
        return Words.numbers.with(
            report.delay.map(milliseconds) ?? none, report.leastReserve.map(milliseconds) ?? none,
            report.late,
            report.lost)
    }

    // MARK: - Clicking: the setup

    /// The first time, and after every change.
    func finish() {
        guard let setup = draft.setup else { return }
        do {
            try engine.change(to: setup)
        } catch {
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
        let page =
            switch help {
            case .microphone: "Privacy_Microphone"
            case .localNetwork: "Privacy_LocalNetwork"
            }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(page)") {
            show(url)
        }
    }

    // MARK: - Clicking: the streams

    func beginChoice() {
        (streamDraft, refusal) = (StreamDraft(), nil)
        page = .choice
        look(after: 0)
    }

    func endChoice() {
        refusal = nil
        page = .status
    }

    /// One click is enough. The page stays, because often there are several.
    func choose(_ found: FoundStream) {
        add { () throws(Engine.AddFailure) in try engine.add(found) }
    }

    func chooseByHand() {
        let draft = streamDraft
        add { () throws(Engine.AddFailure) in
            // Nobody can send to port 0, so it stands for everything that is no port.
            try engine.add(
                "", group: draft.cleanAddress, port: UInt16(draft.port.filter { !$0.isWhitespace }) ?? 0,
                format: draft.isL16 ? .l16 : .l24, channels: draft.channels)
        }
        if refusal == nil { streamDraft = StreamDraft() }
    }

    private func add(_ add: () throws(Engine.AddFailure) -> Void) {
        do throws(Engine.AddFailure) {
            try add()
            refusal = nil
        } catch { refusal = error }
        look(after: 0)
    }

    /// Only asks if somebody would notice it at once.
    func askToRemove(_ report: IncomingReport) {
        if report.state.isPlaying, !self.report.programs.isEmpty {
            notice = .remove(report.stream)
        } else { remove(report.stream) }
    }

    func remove(_ stream: IncomingStream) {
        notice = nil
        do throws(Engine.AddFailure) { try engine.remove(stream.slot) } catch { notice = .notSaved }
        look(after: 0)
    }

    /// Shows where it can be changed, or hides that again.
    func editDelay(of slot: Int) { editedSlot = editedSlot == slot ? nil : slot }

    /// `nil`: like all others.
    func change(delay: Int?, of stream: IncomingStream) {
        guard delay != stream.delay else { return }
        do throws(Engine.AddFailure) { try engine.change(delay: delay, of: stream.slot) } catch {
            notice = .notSaved
        }
        look(after: 0)
    }

    /// For devices that do not find the stream by themselves.
    func copy(_ description: Report.Description) {
        pasteboard.clearContents()
        pasteboard.setString(description.text, forType: .string)
        copied = description.name
        Task {
            try? await Task.sleep(for: .seconds(2))
            copied = nil
        }
    }
}
