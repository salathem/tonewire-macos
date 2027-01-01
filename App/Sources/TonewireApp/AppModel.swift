// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Observation
import TonewireAudio
import TonewireCore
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
        /// All networks that this computer has been in. From there it goes back to the setup.
        case networks
    }

    /// A question or a message above the page.
    enum Notice: Equatable {
        case notSaved, loginNeedsApproval, loginFailed
        /// The new setup would do that. Nothing is changed yet.
        case interrupts(Interruption)
        /// Somebody is listening to this one.
        case remove(IncomingStream)
        /// There is no network right now that could get the clock.
        case clockNotGiven
        /// Nothing would go out any more in the network where we are. Nothing is changed yet.
        case endsSending
    }

    private(set) var page: Page
    var notice: Notice?
    var draft: SetupDraft
    /// Only on the page for changes.
    var startsAtLogin = false
    /// Also only there: the device that gives us the clock, and whether we give it to the network.
    var clockDevice: String?
    var givesClock = false
    private(set) var clockDevices: [SoundDevice] = []
    private var clock: ClockStatus?
    private(set) var report: Report
    /// What the page for the setup has to know about the engine. The report itself changes with every number
    /// that is measured, several times per second. Then macOS would build the page anew every time, also
    /// while somebody has a menu open and chooses from it.
    private(set) var facts: SetupFacts
    /// What the bars show. They fall slowly, so that an eye can follow.
    @ObservationIgnored let board = LevelBoard()
    private(set) var programs = ""
    /// The description of this stream was just copied.
    private(set) var copied: String?

    /// The two halves of the window.
    private(set) var sending: FieldContent
    private(set) var receiving: FieldContent
    /// What lies above them.
    var details: Detail? { didSet { if details != oldValue { lookAtFields() } } }
    /// What was closed last, and when.
    @ObservationIgnored private var dismissed: (detail: Detail, time: TimeInterval)?
    /// Only tests have others.
    @ObservationIgnored var takeClick: () -> Mouse.Click = { .other }
    @ObservationIgnored var time: () -> TimeInterval = { Mouse.now }
    #if DEMO
    /// Hears about every time that something opens or closes, and why.
    @ObservationIgnored var tellsAboutDetails: ((String) -> Void)?
    #endif
    @ObservationIgnored private var seen = Seen()
    @ObservationIgnored private var shownIncoming = Incoming()

    // To listen to a single channel. `heard`: somebody presses its headphones.
    private(set) var heard: Heard?
    private(set) var cueDevices: [SoundDevice] = []
    private(set) var cueProblem: String?
    private(set) var cueState: CueState?
    /// The one that somebody has chosen, perhaps long ago. It stays chosen if it is not there.
    var cueDevice: String? { didSet { if cueDevice != oldValue { chooseCue() } } }
    var cueVolume: Double { didSet { if cueVolume != oldValue { storeCueVolume() } } }

    /// Instead of the network adapter that is missing. Nothing happens until somebody takes it.
    var adapterChoice: WiredInterface.ID?

    /// Only on the page for the networks.
    var networkDrafts: [NetworkDraft] = []
    /// The way to the networks is under «More», and the way back ends there again.
    private(set) var comesFromMore = false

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
    @ObservationIgnored var reveal: (URL) -> Void = { file in
        let isThere = FileManager.default.fileExists(atPath: file.path(percentEncoded: false))
        NSWorkspace.shared.activateFileViewerSelecting([isThere ? file : file.deletingLastPathComponent()])
    }
    @ObservationIgnored private let names = ProgramNames()
    @ObservationIgnored private var isSearching = false
    @ObservationIgnored private var sinceReport = 0.0
    @ObservationIgnored private let cue: (any Cue)?
    @ObservationIgnored private let desk: (any ClockDesk & NetworkDesk)?
    /// `nil`: nobody writes anything down.
    @ObservationIgnored let diary: Diary?
    @ObservationIgnored private var sinceCueHint = 0.0
    private static let hintTime = 5.0
    @ObservationIgnored private var sincePress = 0.0
    /// In seconds. Nobody has to read anything about less.
    private static let moment = 0.3

    init(
        _ engine: Engine, login: any LoginItem, memory: any AppMemory,
        cue: (any Cue)? = nil, desk: (any ClockDesk & NetworkDesk)? = nil, diary: Diary? = nil,
        findInterfaces: @escaping @Sendable () -> [WiredInterface] = WiredInterface.all,
        pasteboard: NSPasteboard = .general, show: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        (self.pasteboard, self.show) = (pasteboard, show)
        (self.engine, self.login, self.memory, self.findInterfaces) = (engine, login, memory, findInterfaces)
        let report = engine.report
        self.report = report
        facts = SetupFacts(report)
        sending = .sending(report, seen: Seen(), hasEverPlayed: memory.hasEverPlayed)
        receiving = .receiving(report, engine.incoming, seen: Seen(), isUnreadable: engine.hasLostIncoming)
        (self.cue, self.desk, self.diary) = (cue, desk, diary)
        cueDevice = memory.cueDevice
        cueVolume = memory.cueVolume ?? CueVolume.usual
        cueDevices = cue?.devices ?? []
        draft = SetupDraft(engine.setup)
        page =
            engine.setup == nil ? .setup(isFirst: true) : memory.hasAskedAboutLogin ? .status : .loginQuestion
        cue?.choose(cueDevice)
        cue?.volume = cueVolume
        desk?.follow(memory.clockDevice)
        clock = desk?.status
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
        board.show([
            .sending: Self.fall(board.levels[.sending] ?? [], to: engine.takeLevels(), after: seconds),
            .receiving: Self.fall(board.levels[.receiving] ?? [], to: takeIncomingLevels(), after: seconds),
        ])
        if heard != nil { listenOn(after: seconds) }
        // Nobody reads as fast as the bars move.
        sinceReport += seconds
        guard seconds == 0 || sinceReport >= 0.25 else { return }
        sinceReport = 0
        let new = engine.report
        let isNews = seconds == 0 || new != report || shownIncoming != engine.incoming
        // Only what is really new: otherwise the whole window would be drawn again every time.
        if new != report { report = new }
        if case let new = SetupFacts(new), new != facts { facts = new }
        lookAtAdapters()
        let playing = names.text(report.programs)
        if playing != programs { programs = playing }
        if report.isSounding, !memory.hasEverPlayed { memory.hasEverPlayed = true }
        if isNews { lookAtFields() }
        lookAtDevices()
        lookAtCue(after: seconds)
        guard page == .choice else { return }
        let (choices, problem) = (engine.choices, engine.searchProblem)
        if choices != self.choices { self.choices = choices }
        if problem != searchProblem { searchProblem = problem }
    }

    /// By input of the card.
    private func takeIncomingLevels() -> [Float] {
        var all = [Float](repeating: 0, count: engine.setup?.channels ?? 0)
        let levels = engine.takeIncomingLevels()
        for stream in engine.incoming.streams {
            for (channel, level) in (levels[stream.slot] ?? []).enumerated() {
                let input = stream.firstInput - 1 + channel
                if input < all.count { all[input] = level }
            }
        }
        return all
    }

    private func lookAtFields() {
        shownIncoming = engine.incoming
        noteSeen()
        let new = (
            FieldContent.sending(report, seen: seen, hasEverPlayed: memory.hasEverPlayed),
            FieldContent.receiving(report, engine.incoming, seen: seen, isUnreadable: hasLostIncoming)
        )
        if new.0 != sending { sending = new.0 }
        if new.1 != receiving { receiving = new.1 }
    }

    /// Somebody looks at the details, so these numbers are no news any more.
    private func noteSeen() {
        switch details {
        case .stream(.own, _), .side(.sending):
            (seen.stalls, seen.leftOut) = (report.gaps?.stalls ?? 0, report.gaps?.missing ?? 0)
        case .stream(.incoming(let slot), _):
            guard let one = report.incoming.first(where: { $0.stream.slot == slot }) else { return }
            (seen.late[slot], seen.lost[slot]) = (one.late, one.lost)
        case .side(.receiving):
            for one in report.incoming {
                (seen.late[one.stream.slot], seen.lost[one.stream.slot]) = (one.late, one.lost)
            }
        default: break
        }
        // Whoever counts from the beginning again has news again.
        for one in report.incoming {
            seen.late[one.stream.slot] = min(seen.late[one.stream.slot] ?? 0, one.late)
            seen.lost[one.stream.slot] = min(seen.lost[one.stream.slot] ?? 0, one.lost)
        }
        seen.stalls = min(seen.stalls, report.gaps?.stalls ?? 0)
        seen.leftOut = min(seen.leftOut, report.gaps?.missing ?? 0)
    }

    /// The only one with a cable is suggested. What somebody has chosen stays, as long as it is there.
    private func lookAtAdapters() {
        let missing = report.missingAdapter
        if let missing, missing.others.contains(where: { $0.id == adapterChoice }) { return }
        let new = missing?.suggestion?.id
        if new != adapterChoice { adapterChoice = new }
    }

    /// Instead of the one that is missing. Nothing works right now, so nobody has to be asked.
    func takeAdapter() {
        guard let missing = report.missingAdapter,
              let chosen = missing.others.first(where: { $0.id == adapterChoice })
        else { return }
        do { try engine.change(to: chosen) } catch { notice = .notSaved }
        look(after: 0)
    }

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
        guard let card = facts.cardName, !draft.cleanName.isEmpty, draft.cleanName != card else {
            return nil
        }
        if facts.isUsed { return Words.nameInUse.with(programs) }
        return page == .setup(isFirst: false) ? Words.nameChanges.text : nil
    }

    /// Streams that would no longer find their inputs with so few channels. `nil`: all of them do.
    var channelWarning: String? {
        guard let last = facts.last, last.inputs.upperBound > draft.channels else { return nil }
        return Words.channelsTooFew.with(last.name, Self.inputs(last.inputs))
    }

    /// As a person says it: "Input 3", or "Inputs 3–4".
    static func inputs(_ inputs: ClosedRange<Int>) -> String {
        inputs.count == 1 ? Words.inputOne.with(inputs.lowerBound)
            : Words.inputSeveral.with(inputs.lowerBound, inputs.upperBound)
    }

    static func address(_ group: UInt32, _ port: UInt16) -> String {
        // As a text, because nobody writes a port with a separator.
        Words.addressIs.with(IPv4.text(group), "\(port)")
    }

    /// From nanoseconds.
    static func withUnit(_ time: Int64?) -> String {
        guard let time else { return "–" }
        return (Double(time) / 1e6).formatted(.number.precision(.fractionLength(1))) + " ms"
    }

    /// `nil`: nobody has counted.
    static func count(_ number: Int?) -> String { number.map { "\($0)" } ?? "–" }

    /// Where the clock comes from, and where it goes.
    var clockLine: NamedText {
        NamedText(memory.clockDeviceName ?? memory.clockDevice ?? "", in: clockText(of: NamedText.place))
    }

    private func clockText(of device: String) -> String {
        guard let clock else {
            let isFromNetwork = report.light == .green && report.setup?.sends == true
            return (isFromNetwork ? Words.clockNetwork : .clockOwn).text
        }
        // As long as another clock counts, it does not matter how our own device is.
        if clock.source == .network { return Words.clockNetwork.text }
        let own = Words.clockOwn.text + (clock.isBlocked ? " · " + Words.clockBlocked.text : "")
        let source = switch clock.device {
        case .measuring: Words.clockMeasures.with(device)
        case .missing: own + " · " + Words.clockDeviceMissing.with(device)
        case .failed(let number): own + " · " + Words.clockDeviceFails.with(device, Int(number))
        default: clock.source == .device ? Words.clockFrom.with(device) : own
        }
        return switch clock.giving {
        case .off, .notNeeded: source
        case .listening: source + " · " + Words.clockListens.text
        case .giving: source + " · " + Words.clockIsGiven.text
        case .impossible: source + " · " + Words.clockIsNotGiven.text
        }
    }

    var hasClockDesk: Bool { desk != nil }
    /// The one that was chosen before, if it is not there.
    var missingClockDevice: String? {
        guard let clockDevice, !clockDevices.contains(where: { $0.id == clockDevice }) else { return nil }
        return clockDevice == memory.clockDevice ? memory.clockDeviceName ?? clockDevice : clockDevice
    }
    /// The clock is about to be given to a network that can only be recognised by our own address.
    var hasNoRouter: Bool {
        givesClock && here?.hasRouter == false && draft.interface == engine.setup?.interface
    }

    /// After the setup, because that one says which network it is about.
    private func changeClock(from interface: String?) {
        guard let desk else { return }
        if clockDevice != desk.followed {
            desk.follow(clockDevice)
            memory.clockDeviceName = clockDevices.first { $0.id == clockDevice }?.name
            memory.clockDevice = clockDevice
        }
        // Another interface is another network, and it only counts where somebody has turned it on.
        if let new = engine.setup, givesClock != desk.isGiving || givesClock && new.interface != interface {
            desk.give(givesClock, on: new.interface)
        }
        clock = desk.status
    }

    // MARK: - Listening to a channel

    var hasCue: Bool { cue != nil }
    /// Something is chosen to listen with.
    var canHear: Bool { cue != nil && cueDevice != nil }
    var cueDeviceName: String? { memory.cueDeviceName }

    /// Somebody presses the headphones of this channel. The first one is 1.
    func press(_ side: Side, _ channel: Int) {
        guard let source = source(side, channel), let cue else { return }
        guard canHear else {
            (cueProblem, sinceCueHint) = (Words.listenChooseFirst.text, 0)
            return
        }
        heard = Heard(side: side, channel: channel)
        (cueProblem, cueState, sincePress) = (nil, nil, 0)
        cue.press(side == .sending ? .sent : .received, source)
        listenOn(after: 0)
    }

    static func text(_ heard: Heard) -> String {
        Words.hearsChannel.with(
            heard.channel, (heard.side == .sending ? Words.delaySending : .delayReceiving).text)
    }

    /// Not if somebody already presses another one.
    func letGo(_ side: Side, _ channel: Int) {
        if heard == Heard(side: side, channel: channel) { releaseCue() }
    }

    /// Also if the window closes, or if it is no longer in front: whoever cannot see it should not hear it
    /// either.
    func releaseCue() {
        guard heard != nil else { return }
        (heard, cueState) = (nil, nil)
        cue?.release()
    }

    /// Whoever cannot press and hold, for example with a screen reader.
    func listenBriefly(_ side: Side, _ channel: Int) {
        press(side, channel)
        Task {
            try? await Task.sleep(for: .seconds(2))
            letGo(side, channel)
        }
    }

    private func source(_ side: Side, _ channel: Int) -> NetworkChannel? {
        guard side == .receiving else {
            return NetworkChannel(slot: (channel - 1) / 8, channel: (channel - 1) % 8)
        }
        guard let stream = engine.incoming.streams.first(where: { $0.inputs.contains(channel) }) else {
            return nil
        }
        return NetworkChannel(slot: stream.slot, channel: channel - stream.firstInput)
    }

    private func chooseCue() {
        releaseCue()
        cueProblem = nil
        cue?.choose(cueDevice)
        // Nobody knows how loud another one is.
        cueVolume = CueVolume.usual
        memory.cueDevice = cueDevice
        memory.cueDeviceName = cueDevices.first { $0.id == cueDevice }?.name
    }

    private func storeCueVolume() {
        cue?.volume = cueVolume
        memory.cueVolume = cueVolume
    }

    private func lookAtDevices() {
        if let desk {
            if case let new = desk.status, new != clock { clock = new }
            if desk.takeRefusal() { notice = .clockNotGiven }
            if desk.takeStoreFailure() { notice = .notSaved }
        }
        if let all = cue?.devices, all != cueDevices { cueDevices = all }
        if case .setup = page, let all = desk?.devices, all != clockDevices { clockDevices = all }
    }

    /// Somebody presses.
    private func listenOn(after seconds: Double) {
        guard let cue, let heard else { return }
        cue.keepAlive()
        sincePress += seconds
        let new: CueState? = switch cue.status {
        case .playing: .playing
        // Usually that takes a moment only the first time. If nothing comes on this channel, nobody has to
        // wait.
        case .waiting where sincePress >= Self.moment && comes(heard): .waiting
        default: nil
        }
        if new != cueState { cueState = new }
    }

    /// Something should be heard there, be it only silence.
    private func comes(_ heard: Heard) -> Bool {
        heard.side == .sending ? report.isSending : receiving.bar(on: heard.channel)?.health == .fine
    }

    private func lookAtCue(after seconds: Double) {
        guard let cue else { return }
        guard heard != nil else {
            // It stays long enough to read it, also after a short press.
            sinceCueHint += max(seconds, 0.25)
            if cueProblem != nil, sinceCueHint >= Self.hintTime { cueProblem = nil }
            return
        }
        sinceCueHint = 0
        let problem: String? = switch cue.status {
        case .missing: Words.cueMissing.text
        case .taken: Words.cueTaken.text
        case .failed(let number): Words.cueFails.with(Int(number))
        default: nil
        }
        if problem != cueProblem { cueProblem = problem }
    }

    // MARK: - Clicking: the setup

    /// The first time, and after every change. It only asks if somebody would hear that.
    func finish() {
        guard let setup = draft.setup else { return }
        if page == .setup(isFirst: false), let interruption = engine.interruption(by: setup) {
            notice = .interrupts(interruption)
        } else { apply() }
    }

    func apply() {
        guard let setup = draft.setup else { return }
        let (interface, draft) = (engine.setup?.interface, draft)
        notice = nil
        do {
            try engine.change(to: setup)
        } catch {
            notice = .notSaved
            return
        }
        // Everything in the window, not only the report: perhaps nothing else ever changes after this.
        look(after: 0)
        let isFirst = page == .setup(isFirst: true)
        page = memory.hasAskedAboutLogin ? .status : .loginQuestion
        approve(setup, draft, isFirst: isFirst, isElsewhere: setup.interface != interface)
        if !isFirst {
            changeLogin()
            changeClock(from: interface)
        }
    }

    /// Whoever only looks around changes nothing.
    func beginChange() {
        (notice, details) = (nil, nil)
        releaseCue()
        draft = SetupDraft(engine.setup, sendsHere: sendsHere)
        startsAtLogin = login.state != .off
        (clockDevice, givesClock) = (desk?.followed, desk?.isGiving ?? false)
        clockDevices = desk?.devices ?? []
        comesFromMore = false
        page = .setup(isFirst: false)
    }

    func cancelChange() { page = .status }

    // MARK: - Clicking: the network

    /// `nil`: nobody knows it yet, or there is none.
    private var here: KnownNetwork? {
        switch desk?.place {
        case .asking(let network), .allowed(let network), .refused(let network): network
        default: nil
        }
    }

    /// As long as nobody knows where we are, only the setup counts.
    private var sendsHere: Bool {
        switch desk?.place {
        case .asking, .refused: false
        default: true
        }
    }

    /// The setup would send, but in this network nobody has allowed it.
    var isOnlySilentHere: Bool { engine.setup?.sends == true && !sendsHere }

    /// Whoever says «Done», and can see on the page that it sends, means the network where he is. But only
    /// if he has decided something about that right there: whoever only changes the delay allows nothing.
    private func approve(_ setup: Setup, _ draft: SetupDraft, isFirst: Bool, isElsewhere: Bool) {
        guard setup.sends, !draft.onlyListens else { return }
        if isFirst || isElsewhere {
            desk?.approve(.ifNobodyHasAnswered, on: setup.interface)
        } else if draft.turnsSendingOn {
            desk?.approve(.turnedOn, on: setup.interface)
        }
    }

    /// Somebody has said that nothing should go out in this network.
    var isRefusedHere: Bool {
        if case .refused = report.place { report.setup?.sends == true } else { false }
    }

    /// Whether sound may go out in the network where we are.
    func answer(sends: Bool) {
        details = nil
        desk?.answer(sends: sends)
        look(after: 0)
    }

    /// Whether this Mac asks before it sends in a new network. If not, it sends everywhere at once.
    var asksFirst: Bool { desk?.asksFirst ?? true }

    /// Whoever turns it off must know what that means, so ask before.
    func change(asksFirst: Bool) {
        memory.asksFirst = asksFirst
        desk?.asksFirst = asksFirst
        look(after: 0)
    }

    var hasNetworks: Bool { desk?.networks.isEmpty == false }

    /// The one where we are comes first, then those that were seen last.
    func beginNetworks() {
        let (all, id) = (desk?.networks ?? [], here?.id)
        networkDrafts = all.map { NetworkDraft($0, isHere: $0.id == id) }.sorted { one, other in
            one.isHere != other.isHere ? one.isHere : one.network.lastSeen > other.network.lastSeen
        }
        comesFromMore = true
        page = .networks
    }

    /// Nothing is lost on the page of the setup.
    func cancelNetworks() {
        draft.show(sendsHere: sendsHere)
        page = .setup(isFirst: false)
    }

    func finishNetworks() {
        let ends = networkDrafts.contains { draft in
            // If nobody has to be asked, only a «no» ends it.
            draft.isHere && (asksFirst
                ? draft.network.sends == true && draft.choice != .sends : draft.choice == .silent)
        }
        if ends, report.isSending, report.isSounding || !report.programs.isEmpty {
            notice = .endsSending
        } else { applyNetworks() }
    }

    func applyNetworks() {
        notice = nil
        guard let desk else { return }
        let choices = Dictionary(uniqueKeysWithValues: networkDrafts.map { ($0.id, $0) })
        // Another one may have been added while somebody was reading.
        let new = desk.networks.compactMap { network in
            choices[network.id].map { $0.applied(to: network) } ?? network
        }
        if new != desk.networks { desk.replace(new) }
        cancelNetworks()
    }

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

    /// Of this build. It rises with every one.
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
    /// The one that people talk about.
    static var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    // MARK: - Clicking: about Tonewire

    static let site = URL(string: "https://tonewire.org")!
    static let source = URL(string: "https://github.com/salathem/tonewire-macos")!

    func open(_ url: URL) { show(url) }

    /// In the Finder. If nothing is written yet, at least where it will be.
    func showDiary() {
        guard let diary else { return }
        diary.finish()
        reveal(diary.file)
    }

    /// See `LoginItem.startAgain`.
    func startAgain() async throws { try await login.startAgain() }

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

    /// Shows more about it. Whoever clicks on it once more wants to be rid of that.
    ///
    /// macOS closes a popover by itself when the mouse goes down. It says so before the click is complete, or
    /// only after it. So with the mouse it counts whether it was open when the mouse went down.
    func open(_ detail: Detail) {
        let click = takeClick()
        var wasOpen = details == detail
        if case .mouse(let down) = click, let dismissed, dismissed.detail == detail {
            wasOpen = wasOpen || dismissed.time > down
        }
        #if DEMO
        let closed = dismissed.map { "\($0.detail) at \($0.time)" } ?? "nothing"
        let decision = wasOpen ? "closes" : "opens"
        tellsAboutDetails?("\(click) on \(detail), closed before: \(closed) -> \(decision)")
        #endif
        dismissed = nil
        details = wasOpen ? nil : detail
    }

    /// Somebody has clicked elsewhere, or pressed the escape key. Not if something else is already open.
    func dismiss(_ detail: Detail) {
        #if DEMO
        let remark = details == detail ? "" : ", but it was not open any more"
        tellsAboutDetails?("\(detail) is closed at \(time())\(remark)")
        #endif
        guard details == detail else { return }
        details = nil
        dismissed = (detail, time())
    }

    /// A stream, or an offer. `at`: the channel where somebody has clicked on its bar. `nil`: somewhere else.
    func click(_ kind: FieldContent.Bar.Kind, at channel: Int? = nil) {
        switch kind {
        case .add: beginChoice()
        case .turnOn:
            // Only whoever says «Done» there really sends.
            beginChange()
            draft.onlyListens = false
        case .allowHere: open(.side(.sending))
        case .own, .incoming:
            let bars = sending.bars + receiving.bars
            let begin = bars.first { $0.kind == kind }?.channels.lowerBound
            guard let first = channel ?? begin else { return }
            open(.stream(kind, at: first))
        }
    }

    func beginChoice() {
        details = nil
        releaseCue()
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
            // A question on top of a popover would be one window too many.
            (notice, details) = (.remove(report.stream), nil)
        } else { remove(report.stream) }
    }

    func remove(_ stream: IncomingStream) {
        (notice, details) = (nil, nil)
        do throws(Engine.AddFailure) { try engine.remove(stream.slot) } catch { notice = .notSaved }
        look(after: 0)
    }

    /// `nil`: like all others.
    func change(delay: Int?, of stream: IncomingStream) {
        guard delay != stream.delay else { return }
        do throws(Engine.AddFailure) { try engine.change(delay: delay, of: stream.slot) } catch {
            notice = .notSaved
        }
        look(after: 0)
    }

    /// Of everything that goes out.
    func change(sendDelay: Int) {
        change { $0.sendDelay = sendDelay }
    }

    func turnSendingOff() {
        details = nil
        change { $0.sends = false }
    }

    private func change(_ change: (inout Setup) -> Void) {
        guard var setup = engine.setup else { return }
        change(&setup)
        guard setup != engine.setup else { return }
        do { try engine.change(to: setup) } catch { notice = .notSaved }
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

/// Somebody presses the headphones of this channel. The first one is 1.
struct Heard: Equatable {
    var side: Side
    var channel: Int
}

/// What somebody hears who presses.
enum CueState { case waiting, playing }

/// What somebody has to know who changes the setup. No numbers, so it hardly ever changes.
struct SetupFacts: Equatable {
    var hasCard: Bool
    var cardName: String?
    /// Programs play into the card, or record from it.
    var isUsed: Bool
    /// The stream on the last inputs.
    var last: IncomingStream?
    /// macOS will ask for it, because the card cannot share its sound in another way.
    var needsMicrophone: Bool

    init(_ report: Report) {
        (hasCard, cardName) = (report.hasCard, report.cardName)
        (isUsed, last) = (!report.programs.isEmpty, report.incoming.last?.stream)
        needsMicrophone = if case .microphone = report.way { true } else { false }
    }
}
