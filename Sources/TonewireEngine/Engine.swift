// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import os
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// Brings the sound of the card "Tonewire" into the network, and streams from the network to its inputs, from
/// the moment it is set up, for ever.
///
/// Whatever goes missing, be it the card, the cable, the address, the clock or the device at the other end,
/// it tries again until it is back. `report` says at any time how it is.
///
/// It works on a thread of its own, because the audio system sometimes takes long to answer. A window never
/// has to wait for it.
public final class Engine: Sendable {
    /// Why a stream was not taken.
    public enum AddFailure: Error, Equatable {
        case refused(Incoming.Refusal)
        /// The file could not be written.
        case notStored
    }

    private struct Shared {
        var wish: Worker.Wish
        var report: Report
        /// When the step began that is still running. `nil`: none is.
        var began: Int64?
        // What the worker uses right now. All of them may be asked from any thread.
        var meter: LevelMeter?
        var outlet: (any StreamOutlet)?
        var search: (any StreamSearch)?
        var inlet: (any StreamInlet)?
        var isRunning = false
        // For the healer.
        var situation = Healer.Situation()
        var healing = Healer.State.calm
        /// What the worker should begin anew. It does that before its next step.
        var reopens: Set<Healer.Part> = []
        var restarts = false
        var sight = Chronicle.Sight()
        /// `nil`: it is there, or nobody has looked yet.
        var missingAdapter: MissingAdapter?
    }

    /// Only the queue of the healer uses it.
    private final class Care: Sendable {
        // Data races: everything in here runs on one queue, one after the other.
        nonisolated(unsafe) var healer: Healer
        nonisolated(unsafe) var chronicle = Chronicle()
        nonisolated(unsafe) var adapters = AdapterSearch()
        nonisolated(unsafe) var timer: (any DispatchSourceTimer)?
        let queue = DispatchQueue(label: "org.tonewire.healer", qos: .userInitiated)

        init(_ healer: Healer) { self.healer = healer }
    }

    /// If one step takes longer, the audio system hangs.
    private static let hangsAfter = 8 * FrameTime.second
    private static let pause = DispatchTimeInterval.milliseconds(250)
    /// So long it takes until all streams have said goodbye.
    private static let goodbye: UInt32 = 300_000
    private static let log = Logger(subsystem: "org.tonewire.mac", category: "engine")

    private let store: SetupStore
    private let parts: Worker.Parts
    private let shared: Mutex<Shared>
    /// `nil`: nobody looks for the adapter, for example in a demo.
    private let adapters: AdapterSearch.Place?
    /// Whoever changes the setup or the incoming streams holds it, from reading them until they are stored.
    private let changing = Mutex(())
    private let hasNews = Atomic(false)
    private let isStopping = Atomic(false)
    /// `nil`: nothing begins anew by itself, for example in a demo.
    private let care: Care?
    private let diary: Diary?
    private let alarm = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    /// There was a setup, but nobody can read it.
    public let hasLostSetup: Bool
    /// The same for the streams that somebody had chosen.
    public let hasLostIncoming: Bool

    /// The real one. It opens no card and sends nothing until `start` is called, and until somebody has set
    /// it up. The window needs the desk and the cue too, so both come from outside.
    public convenience init(
        store: SetupStore = .usual, desk: SystemDesk, cue: SystemCue, diary: Diary? = nil,
        usesMicrophone: Bool = false
    ) {
        self.init(
            store,
            Worker.Parts(
                card: TonewireCard(usesMicrophone: usesMicrophone),
                openOutlet: { NetworkOutlet(interface: $0, desk) },
                openInlet: { NetworkInlet(interface: $0, into: $1, through: cue.tap($1)) },
                openSearch: { NetworkSearch(interface: $0) }, desk: desk,
                tap: { cue.tap($0, slot: $1) }), diary: diary, adapters: AdapterSearch.Place())
    }

    init(
        _ store: SetupStore, _ parts: Worker.Parts, heals: Bool = true, diary: Diary? = nil,
        adapters: AdapterSearch.Place? = nil
    ) {
        self.store = store
        self.adapters = adapters
        self.parts = parts
        care = heals ? Care(Healer()) : nil
        self.diary = diary
        let (setup, incoming) = (store.load(), store.loadIncoming())
        hasLostSetup = setup == .unreadable
        hasLostIncoming = incoming == .unreadable
        var wish = Worker.Wish()
        if case .found(let it) = setup { wish.setup = it }
        if case .found(let it) = incoming { wish.incoming = it }
        wish.mayRename = store.hasNewName
        let light = Light.orange(wish.setup == nil ? .notSetUp : .preparing)
        shared = Mutex(Shared(wish: wish, report: Report(light: light, setup: wish.setup)))
    }

    // MARK: - From any thread

    /// Only once. Until `stop` it stays alive, even if nobody holds on to it.
    public func start() {
        shared.withLock { $0.isRunning = true }
        let thread = Thread { self.run() }
        thread.name = "Tonewire engine"
        thread.qualityOfService = .userInitiated
        thread.start()
        beginCare()
    }

    /// Fades out, says goodbye and closes the card. Returns when that is done, after about a third of a
    /// second.
    public func stop() {
        guard shared.withLock({ content in
            defer { content.isRunning = false }
            return content.isRunning
        }) else { return }
        isStopping.store(true, ordering: .relaxed)
        care?.queue.sync { care?.timer?.cancel() }
        alarm.signal()
        if finished.wait(timeout: .now() + 2) == .timedOut {
            // The audio system hangs. The others should know all the same that nothing more comes.
            shared.withLock(\.outlet)?.stop()
            usleep(Self.goodbye)
        }
    }

    public var report: Report {
        shared.withLock { content in
            var report = content.report
            // Perhaps the engine does not know the newest setup yet.
            if report.setup != content.wish.setup {
                report.setup = content.wish.setup
                report.light = .orange(content.wish.setup == nil ? .notSetUp : .preparing)
                (report.isSending, report.descriptions) = (false, [])
            }
            // A stream that is gone from the list should also be gone from the window at once.
            let slots = content.wish.incoming.streams
            report.incoming = slots.map { stream in
                report.incoming.first { $0.stream == stream }
                    ?? IncomingReport(stream: stream, state: .checking)
            }
            if let began = content.began, HostClock.now - began > Self.hangsAfter {
                report.light = .orange(.audioSystemHangs)
            }
            // If it has just come back, everything works before anybody has looked again.
            if let missing = content.missingAdapter, !report.light.isWorking {
                (report.missingAdapter, report.light) = (missing, .orange(.network(.noInterface)))
            }
            report.light = Self.light(report.light, content.healing)
            return report
        }
    }

    /// While something begins anew, nobody has to do anything. After that, whoever only waits would wait for
    /// ever.
    static func light(_ light: Light, _ healing: Healer.State) -> Light {
        guard case .orange(let reason) = light else { return light }
        let canHeal: Bool = switch reason {
        case .cardFails, .cardNotLoaded, .network(.system), .network(.portTaken): true
        default: false
        }
        return switch healing {
        case .calm: light
        case .reconnecting: reason.isWaiting || canHeal ? .orange(.reconnecting) : light
        case .gaveUp: reason.isWaiting ? .orange(.gaveUp) : light
        }
    }

    public var setup: Setup? { shared.withLock(\.wish.setup) }

    /// How long the sound will pause if somebody changes to this setup now. `nil`: it does not, or nobody
    /// plays or records anything.
    public func interruption(by new: Setup) -> Interruption? {
        let (wish, report) = (shared.withLock(\.wish), report)
        guard let old = wish.setup else { return nil }
        return Interruption(Restart(from: old, to: new, wish.incoming), from: old, to: new, report)
    }

    /// Stores it, and then uses it. With another name, the card goes away for half a second, and programs may
    /// have to choose it again. So tell the user before, and who is using it: `report.programs`.
    ///
    /// What goes out pauses until it has listened at the address again, about 13 seconds. What comes in only
    /// pauses if the card gets other channels, or if it is another interface. Another delay costs only a
    /// moment. If it is the same as before, nothing happens at all.
    public func change(to setup: Setup) throws(SetupStore.Failure) {
        guard setup.problem == nil else { throw SetupStore.Failure() }
        let isStored = changing.withLock { _ in
            do { try store.save(setup) } catch { return false }
            store.hasNewName = shared.withLock { content in
                let old = content.wish.setup
                // Nobody has looked for this one yet.
                if old?.interface != setup.interface || old?.interfaceHardware != setup.interfaceHardware {
                    content.missingAdapter = nil
                }
                content.wish.setup = setup
                content.wish.mayRename = content.report.cardName != setup.name
                return content.wish.mayRename
            }
            return true
        }
        guard isStored else { throw SetupStore.Failure() }
        alarm.signal()
    }

    /// Somebody wants to use another network adapter from now on, and everything else as before. Whether sound
    /// may go out in the network there, is asked as everywhere.
    public func change(to adapter: WiredInterface) throws(SetupStore.Failure) {
        guard var new = setup else { return }
        (new.interface, new.interfaceTitle) = (adapter.id, adapter.title)
        new.interfaceHardware = adapter.hardware
        try change(to: new)
    }

    /// On the queue of the healer. Nothing here needs a network, so it also works if everything else hangs.
    private func lookForAdapter(_ care: Care, at now: Int64) {
        guard let adapters, let setup else { return }
        let number = adapters.number(setup.interface)
        guard care.adapters.isDue(setup, number: number, at: now) else { return }
        let finding = AdapterSearch.find(setup, in: adapters.all())
        var (new, missing) = (setup, nil as MissingAdapter?)
        switch finding {
        case .fine: break
        case .learned(let hardware): new.interfaceHardware = hardware
        case .moved(let to):
            (new.interface, new.interfaceTitle) = (to.id, to.title)
            diary?.write("The network adapter has another name now: \(to.id), and not \(setup.interface)")
        case .missing(let it): missing = it
        }
        let isMoved = new.interface != setup.interface
        care.adapters.looked(
            new, number: isMoved ? adapters.number(new.interface) : number, at: now, isFine: missing == nil)
        changing.withLock { _ in
            let isCurrent = shared.withLock { content in
                // Somebody has changed it in the meantime.
                guard content.wish.setup == setup else { return false }
                (content.wish.setup, content.missingAdapter) = (new, missing)
                return true
            }
            // If nobody can store it, it is found again after the next start.
            if isCurrent, new != setup { try? store.save(new) }
        }
        alarm.signal()
    }

    /// The highest level of every channel that programs play, since somebody last asked. 1 is full level.
    /// Only one may ask.
    public func takeLevels() -> [Float] { shared.withLock(\.meter)?.takeAll() ?? [] }

    // MARK: - What comes in

    public var incoming: Incoming { shared.withLock(\.wish.incoming) }

    /// Everything that is being announced in the network, and what could be done with it.
    public var choices: [FoundStream] {
        let (wish, search) = shared.withLock { ($0.wish, $0.search) }
        guard let setup = wish.setup, let search else { return [] }
        return wish.incoming.choices(in: search.report.streams, setup)
    }

    /// Why nothing can be found. `nil`: from our side everything is fine.
    public var searchProblem: NetworkProblem? { shared.withLock(\.search)?.report.problem }

    /// Takes it from now on. It lies on the next free inputs of the card.
    public func add(_ found: FoundStream) throws(AddFailure) {
        try changeIncoming { incoming, setup throws(Incoming.Refusal) in try incoming.add(found.entry, setup)
        }
    }

    /// The same for one that is not announced. `format` must be right: otherwise nobody hears anything.
    public func add(
        _ name: String, group: String, port: UInt16, format: SampleFormat, channels: Int
    ) throws(AddFailure) {
        try changeIncoming { incoming, setup throws(Incoming.Refusal) in
            try incoming.add(name, group: group, port: port, format: format, channels: channels, setup)
        }
    }

    /// Its inputs are silent from now on, and free. All others stay where they are.
    public func remove(_ slot: Int) throws(AddFailure) {
        try changeIncoming { incoming, _ throws(Incoming.Refusal) in incoming.remove(slot) }
    }

    /// In milliseconds, see `SoundDelay`. `nil`: like all others. Only this stream pauses for a moment.
    public func change(delay: Int?, of slot: Int) throws(AddFailure) {
        try changeIncoming { incoming, _ throws(Incoming.Refusal) in incoming.change(delay: delay, of: slot) }
    }

    private func changeIncoming(
        _ change: (inout Incoming, Setup) throws(Incoming.Refusal) -> Void
    ) throws(AddFailure) {
        // Outside of it, because a typed error does not get out of there.
        var failure: AddFailure?
        changing.withLock { _ in
            var (incoming, setup) = shared.withLock { ($0.wish.incoming, $0.wish.setup) }
            guard let setup else { return }
            do throws(Incoming.Refusal) { try change(&incoming, setup) } catch {
                failure = .refused(error)
                return
            }
            do throws(SetupStore.Failure) { try store.save(incoming) } catch {
                failure = .notStored
                return
            }
            shared.withLock { $0.wish.incoming = incoming }
        }
        if let failure { throw failure }
        alarm.signal()
    }

    /// By slot, the highest level of every channel since somebody last asked. Only one may ask.
    public func takeIncomingLevels() -> [Int: [Float]] {
        let (inlet, streams) = shared.withLock { ($0.inlet, $0.wish.incoming.streams) }
        guard let inlet else { return [:] }
        return Dictionary(uniqueKeysWithValues: streams.map { stream in
            (stream.slot, (0..<stream.channels).map { channel in
                NetworkChannel(slot: stream.slot, channel: channel).map(inlet.takePeak) ?? 0
            })
        })
    }

    // MARK: - The thread

    private func run() {
        var worker = Worker(parts, lastVersion: store.lastVersion, listeners)
        parts.card.watch { [weak self] in
            self?.hasNews.store(true, ordering: .relaxed)
            self?.alarm.signal()
        }
        parts.desk.watch { [weak self] in self?.alarm.signal() }
        var (light, isCardLed) = (nil as Light?, false)
        while !isStopping.load(ordering: .relaxed) {
            var (wish, reopens, restarts, isReplaced) = shared.withLock { content in
                defer { (content.reopens, content.restarts) = ([], false) }
                content.began = HostClock.now
                let isReplaced = content.missingAdapter?.isReplaced == true
                return (content.wish, content.reopens, content.restarts, isReplaced)
            }
            let setup = wish.setup
            // Another adapter has the name of the chosen one. So for everybody it is as if there were none.
            if isReplaced { wish.setup?.interface = "" }
            if restarts {
                worker.stop()
                usleep(Self.goodbye)
                worker = Worker(parts, lastVersion: store.lastVersion, listeners)
            } else {
                for part in reopens { worker.reopen(part) }
            }
            let hasNews = hasNews.exchange(false, ordering: .relaxed)
            var report = worker.step(at: HostClock.now, asleep: Self.asleep, wish, hasNews: hasNews)
            if isReplaced { report.setup = setup }
            shared.withLock { content in
                content.began = nil
                content.report = report
                content.meter = worker.sending?.meter
                content.outlet = worker.sending?.outlet
                content.search = worker.listening?.search
                content.inlet = worker.listening?.inlet
                content.situation = worker.situation
                content.sight = sight(report, worker)
            }
            if report.isCardLed != isCardLed {
                isCardLed = report.isCardLed
                let what = isCardLed ? "follows another clock" : "has the clock of this computer"
                Self.log.notice("The card \(what, privacy: .public)")
            }
            if report.light != light {
                light = report.light
                Self.log.notice("\(String(describing: report.light), privacy: .public)")
            }
            _ = alarm.wait(timeout: .now() + Self.pause)
            // Several messages at once are worth only one look.
            while alarm.wait(timeout: .now()) == .success {}
        }
        worker.stop()
        usleep(Self.goodbye)
        finished.signal()
    }

    // MARK: - Healing

    /// On a queue of its own: perhaps it is the worker that hangs.
    private func beginCare() {
        guard let care else { return }
        let timer = DispatchSource.makeTimerSource(queue: care.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.look(after: care) }
        care.timer = timer
        timer.resume()
    }

    private func look(after care: Care) {
        let now = HostClock.now
        var (situation, sight, began) = shared.withLock { ($0.situation, $0.sight, $0.began) }
        if let began, now - began > Self.hangsAfter {
            // Nobody knows how the parts are, and nothing in this program can do anything about it.
            situation = Healer.Situation()
            sight.light = .orange(.audioSystemHangs)
        }
        for line in care.chronicle.note(sight, at: now) { diary?.write(line) }
        lookForAdapter(care, at: now)
        let step = care.healer.step(situation, at: now)
        let state = care.healer.state
        let before = shared.withLock { content in
            defer { content.healing = state }
            return content.healing
        }
        if state != before, state != .reconnecting {
            diary?.write(state == .calm ? "Healed" : "Nothing has helped so far. It goes on trying, but seldom")
        }
        guard let step else { return }
        perform(step, why: Chronicle.reason(sight.light))
    }

    private func perform(_ step: Healer.Step, why: String) {
        switch step {
        case .reopen(let part):
            note("Begins anew: \(part). Reason: \(why)")
            shared.withLock { _ = $0.reopens.insert(part) }
            alarm.signal()
        case .restartEngine(let part):
            note("Begins anew: the whole engine, because of \(part). Reason: \(why)")
            shared.withLock { $0.restarts = true }
            alarm.signal()
        }
    }

    /// How the sound of programs comes to us, and why, in the words of the `Diary`. Always in English.
    public static func reason(_ way: SoundWay) -> String { Chronicle.word(way) }

    #if DEMO
    /// As if the adapter were gone. `nil`: it is there again.
    public func pretendMissing(_ adapter: MissingAdapter?) { shared.withLock { $0.missingAdapter = adapter } }

    /// As if something had not worked for a while.
    public func pretendTrouble(isOver: Bool) {
        shared.withLock { $0.healing = isOver ? .gaveUp : .reconnecting }
    }
    #endif

    private func note(_ text: String) {
        diary?.write(text)
        Self.log.notice("\(text, privacy: .public)")
    }

    private func sight(_ report: Report, _ worker: Worker) -> Chronicle.Sight {
        var sight = Chronicle.Sight()
        (sight.interface, sight.asksFirst) = (report.setup?.interface, parts.desk.asksFirst)
        (sight.address, sight.clock) = (parts.desk.address, parts.desk.clock)
        (sight.place, sight.light, sight.isSending) = (report.place, report.light, report.isSending)
        (sight.hasCard, sight.dropouts) = (report.cardName != nil, worker.dropouts)
        sight.cannotAnnounce = worker.cannotAnnounce
        if report.isSending { (sight.way, sight.delay) = (report.way, worker.delay) }
        for one in report.incoming {
            let address = "\(IPv4.text(one.stream.group)):\(one.stream.port)"
            sight.incoming[one.stream.slot] = (address, one.state)
        }
        return sight
    }

    /// What the worker finds out, and what has to be stored.
    private var listeners: Worker.Listeners {
        Worker.Listeners(
            announced: { [store] in store.lastVersion = $0 },
            named: { [self] name in
                store.hasNewName = shared.withLock { content in
                    // Perhaps somebody has already chosen another one.
                    if content.wish.setup?.name == name { content.wish.mayRename = false }
                    return content.wish.mayRename
                }
            },
            followed: { [self] old, new in
                // If nobody can store it, it is found again after the next start.
                try? changeIncoming { incoming, _ throws(Incoming.Refusal) in incoming.replace(old, with: new)
                }
            })
    }

    /// The one clock goes on while the computer sleeps, the other one does not.
    private static var asleep: Int64 {
        HostClock.time(ofTicks: mach_continuous_time()) - HostClock.time(ofTicks: mach_absolute_time())
    }
}
