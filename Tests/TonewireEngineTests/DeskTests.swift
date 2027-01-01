// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Synchronization
import Testing
import TonewireCore
@testable import TonewireAudio
@testable import TonewireEngine
@testable import TonewireNet

private let second = FrameTime.second
private let other = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-02:0")!

/// A network with this name. Nobody has answered anything in it, unless a test says so.
private func network(_ id: String, _ sends: Bool? = nil, givesClock: Bool = false) -> KnownNetwork {
    KnownNetwork(
        id: id, hasRouter: true, range: "192.0.2.0/24", lastSeen: 1, sends: sends, givesClock: givesClock)
}

/// An interface that does not exist. Nothing is sent, and nobody listens. **It calls back at once when it
/// changes,** on the same thread, exactly like the real one. So whoever holds a lock while he asks it for
/// something hangs here.
private final class PretendedRoom: Room {
    struct Content {
        var place = NetworkWatch.Status.recognising
        var withoutAddressSince: Int64?
        var networks: [KnownNetwork]
        var wantsToSend = false
        var asksFirst = true
        var clock = NetworkClock.Status.searching
        var reading: ClockEstimator.Clock?
        /// Somebody else already gives the clock.
        var otherClock: PTPClock?
        var starts = 0
        var stops = 0
        var changed: @Sendable () -> Void = {}
    }
    static let own = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-01:0")!
    let interface: String
    private let content: Mutex<Content>

    init(_ interface: String, _ networks: [KnownNetwork]) {
        self.interface = interface
        content = Mutex(Content(networks: networks))
    }

    var now: Content { content.withLock(\.self) }

    func change(_ change: (inout Content) -> Void) {
        let changed = content.withLock { content in
            change(&content)
            return content.changed
        }
        changed()
    }

    /// The cable is in this network now. `nil`: in none.
    func move(to id: String?) {
        change { content in
            guard let id else { return content.place = .nowhere(.noAddress) }
            if !content.networks.contains(where: { $0.id == id }) { content.networks.append(network(id)) }
            content.decide(id) { _ in }
        }
    }

    func start(_ changed: @escaping @Sendable () -> Void) {
        content.withLock { ($0.starts, $0.changed) = ($0.starts + 1, changed) }
    }
    func stop() { content.withLock { ($0.stops, $0.changed) = ($0.stops + 1, {}) } }
    var place: NetworkWatch.Status { now.place }
    var left: LeftPlace? { nil }
    var withoutAddressSince: Int64? { now.withoutAddressSince }
    var networks: [KnownNetwork] { now.networks }
    func wantToSend(_ yes: Bool) { change { $0.wantsToSend = yes } }
    func askFirst(_ yes: Bool) { content.withLock { $0.asksFirst = yes } }
    func answer(sends: Bool) -> Bool { decide { $0.sends = sends } }
    func giveClock(_ yes: Bool) -> Bool { decide { $0.givesClock = yes } }
    func replace(_ networks: [KnownNetwork]) { change { $0.networks = networks } }

    private func decide(_ what: (inout KnownNetwork) -> Void) -> Bool {
        guard let id = now.here?.id else { return false }
        change { $0.decide(id, what) }
        return true
    }

    var address: UInt32? { now.here == nil ? nil : 0xC000_0207 }
    var clock: NetworkClock.Status { now.clock }
    var clockHeard: Int64? { nil }
    func reopenClock() {}
    func reading(at _: Int64) -> ClockEstimator.Clock? { now.reading }
    var leader: NetworkClockLeader.Status {
        let now = now
        guard let here = now.here, here.givesClock, !now.wantsToSend || here.sends == true else {
            return .off
        }
        return now.otherClock.map { .following($0) } ?? .leading(Self.own)
    }
}

extension PretendedRoom.Content {
    var here: KnownNetwork? {
        switch place {
        case .asking(let network), .allowed(let network), .refused(let network): network
        default: nil
        }
    }

    mutating func decide(_ id: String, _ what: (inout KnownNetwork) -> Void) {
        guard let i = networks.firstIndex(where: { $0.id == id }) else { return }
        what(&networks[i])
        place = switch networks[i].sends {
        case true?: .allowed(networks[i])
        case false?: .refused(networks[i])
        case nil: .asking(networks[i])
        }
    }
}

/// A sound card that does not exist. It runs ten millionths faster than this computer, and nobody hears it.
struct PretendedOutputs: OutputDevices {
    final class Content: Sendable {
        let devices = Mutex([AudioDeviceClock.Device(uid: "two", name: "Interface")])
        let questions = Atomic(0)
        let openings = Atomic(0)
        let closings = Atomic(0)
        /// It takes until somebody says otherwise.
        let hangs = Atomic(false)
    }
    let content = Content()

    func all(for _: OutputPurpose) -> [AudioDeviceClock.Device] {
        content.questions.add(1, ordering: .relaxed)
        while content.hangs.load(ordering: .relaxed) { usleep(1000) }
        return content.devices.withLock(\.self)
    }

    func open(
        _ uid: String, for _: OutputPurpose, _ make: (_ rate: Double) -> (any OutputBlocks)?
    ) throws(OutputFailure) -> any OpenOutput {
        guard content.devices.withLock({ $0.contains { $0.uid == uid } }) else { throw .missing }
        guard let blocks = make(48_000) else { throw OutputFailure(number: 1) }
        content.openings.add(1, ordering: .relaxed)
        return Opened(blocks, content)
    }

    private final class Opened: OpenOutput {
        private final class Flag: Sendable { let isSet = Atomic(false) }
        private let isClosing = Flag()
        private let content: Content
        let rate: Double? = 48_000

        init(_ blocks: any OutputBlocks, _ content: Content) {
            self.content = content
            precondition(startThread("Pretended card") { [isClosing] in
                let samples = AudioBufferList.allocate(maximumBuffers: 1)
                defer { free(samples.unsafeMutablePointer) }
                let begin = HostClock.now
                var frame = 0.0
                while !isClosing.isSet.load(ordering: .relaxed) {
                    let time = begin + Int64(frame / 48_000 * 1e9 / (1 + 10e-6))
                    var stamp = AudioTimeStamp()
                    (stamp.mSampleTime, stamp.mHostTime) = (frame, HostClock.ticks(at: time))
                    stamp.mFlags = [.sampleTimeValid, .hostTimeValid]
                    blocks.play(samples, at: stamp)
                    frame += 480
                    mach_wait_until(HostClock.ticks(at: time + 10 * FrameTime.millisecond))
                }
            } == 0)
        }

        func close() {
            isClosing.isSet.store(true, ordering: .relaxed)
            content.closings.add(1, ordering: .relaxed)
        }
    }
}

private struct Stage {
    final class Notes: Sendable {
        /// All rooms that were ever opened.
        let rooms = Mutex<[PretendedRoom]>([])
        /// Everything that was ever stored.
        let stored = Mutex<[[KnownNetwork]]>([])
        let failsToStore = Atomic(false)
        let changes = Atomic(0)
    }
    struct Full: Error {}
    let outputs = PretendedOutputs()
    let notes = Notes()
    let desk: SystemDesk

    init(device: String? = nil, _ networks: [KnownNetwork] = []) {
        desk = SystemDesk(
            AudioDeviceClock(uid: device, outputs), DeviceList { [outputs] in outputs.all(for: .pace) },
            networks,
            { [notes] networks in
                if notes.failsToStore.load(ordering: .relaxed) { throw Full() }
                notes.stored.withLock { $0.append(networks) }
            }
        ) { [notes] interface, networks in
            let new = PretendedRoom(interface, networks)
            notes.rooms.withLock { $0.append(new) }
            return new
        }
        desk.watch { [notes] in notes.changes.add(1, ordering: .relaxed) }
    }

    var room: PretendedRoom { notes.rooms.withLock { $0.last! } }
    var stored: [KnownNetwork]? { notes.stored.withLock(\.last) }

    func until(_ isTrue: () -> Bool) -> Bool {
        let end = ContinuousClock.now + .seconds(15)
        while !isTrue() {
            guard ContinuousClock.now < end else { return false }
            usleep(5000)
        }
        return true
    }
}

/// Where we are, and what somebody has answered there.
@Suite struct NetworkDeskTests {
    @Test("One room per interface, only as long as somebody needs it, and everything it learns is stored")
    func rooms() {
        let stage = Stage([network("home", true)])
        let desk = stage.desk
        #expect(desk.place == nil && desk.networks == [network("home", true)])
        desk.wantToSend(true)
        desk.use("en7")
        desk.use("en7")
        let first = stage.room
        #expect(stage.notes.rooms.withLock(\.count) == 1 && first.now.starts == 1 && first.now.wantsToSend)
        #expect(desk.place == .recognising)
        first.move(to: "home")
        #expect(desk.place == .allowed(network("home", true)))
        // The engine hears about it at once.
        #expect(stage.notes.changes.load(ordering: .relaxed) > 0)
        first.move(to: "hall")
        #expect(desk.place == .asking(network("hall")))
        #expect(stage.until { stage.stored == [network("home", true), network("hall")] })
        // What it has learned goes on to the next one.
        desk.use("en8")
        #expect(first.now.stops == 1 && stage.room.interface == "en8" && stage.room.now.wantsToSend)
        #expect(stage.room.networks.map(\.id) == ["home", "hall"])
        desk.wantToSend(false)
        #expect(!stage.room.now.wantsToSend)
        desk.use(nil)
        #expect(stage.room.now.stops == 1 && desk.place == nil && desk.networks.map(\.id) == ["home", "hall"])
    }

    @Test("The answer counts where we are, and is stored. Without a network there is nothing to answer")
    func answers() {
        let stage = Stage()
        let desk = stage.desk
        #expect(!desk.answer(sends: true))
        desk.use("en7")
        #expect(!desk.answer(sends: true) && desk.networks.isEmpty)
        stage.room.move(to: "hall")
        #expect(desk.answer(sends: true) && desk.place == .allowed(network("hall", true)))
        #expect(stage.until { stage.stored == [network("hall", true)] })
        stage.room.move(to: "elsewhere")
        #expect(desk.place == .asking(network("elsewhere")))
        #expect(desk.answer(sends: false) && desk.place == .refused(network("elsewhere", false)))
        #expect(stage.until { stage.stored == [network("hall", true), network("elsewhere", false)] })
        // Somebody edits the list, also while nothing runs.
        desk.replace([network("hall", false)])
        #expect(stage.until { stage.stored == [network("hall", false)] })
        desk.use(nil)
        desk.replace([])
        #expect(desk.networks.isEmpty && stage.until { stage.stored == [] })
    }

    @Test("An answer that cannot be stored: it says so once") func failure() {
        let stage = Stage()
        stage.desk.use("en7")
        stage.notes.failsToStore.store(true, ordering: .relaxed)
        stage.room.move(to: "hall")
        #expect(stage.until { stage.desk.takeStoreFailure() } && !stage.desk.takeStoreFailure())
    }

    /// What was answered there before, what somebody means with «Done», and what counts after that.
    @Test("«Done» counts as an answer only for whoever means it", arguments: [
        (nil, Approval.ifNobodyHasAnswered, true), (true, .ifNobodyHasAnswered, true),
        // Another interface makes no yes out of a no.
        (false, .ifNobodyHasAnswered, false),
        (nil, .turnedOn, true), (false, .turnedOn, true), (true, .turnedOn, true),
    ] as [(Bool?, Approval, Bool?)])
    func approvals(_ case: (before: Bool?, approval: Approval, after: Bool?)) {
        let stage = Stage([network("home", `case`.before)])
        let desk = stage.desk
        desk.use("en7")
        stage.room.move(to: "home")
        let old = stage.room
        // The engine has not changed to the other interface yet, so it does not count here.
        desk.approve(`case`.approval, on: "en8")
        desk.work(at: 0)
        #expect(old.networks[0].sends == `case`.before)
        desk.use("en8")
        // It takes a while until it is certain where we are.
        for time in 0..<60 { desk.work(at: Int64(time) * second) }
        stage.room.move(to: "home")
        desk.work(at: 60 * second)
        #expect(stage.room.networks[0].sends == `case`.after)
        // It counts for this network and never for the next one.
        stage.room.move(to: "hall")
        for time in 61..<70 { desk.work(at: Int64(time) * second) }
        #expect(desk.place == .asking(network("hall")))
    }

    @Test("The cable is in, but nobody gives us an address: after fifteen seconds somebody should know")
    func noAddress() {
        let stage = Stage()
        #expect(!stage.desk.lacksAddress(at: 100 * second))
        stage.desk.use("en7")
        #expect(!stage.desk.lacksAddress(at: 100 * second))
        stage.room.change { $0.withoutAddressSince = 100 * second }
        #expect(!stage.desk.lacksAddress(at: 115 * second - 1) && stage.desk.lacksAddress(at: 115 * second))
        stage.room.change { $0.withoutAddressSince = nil }
        #expect(!stage.desk.lacksAddress(at: 200 * second))
    }

    @Test("There is no network when somebody says «Done»: the next one is asked about") func noNetwork() {
        let stage = Stage()
        stage.desk.use("en7")
        stage.desk.approve(.ifNobodyHasAnswered, on: "en7")
        stage.room.move(to: nil)
        for time in 0..<8 { stage.desk.work(at: Int64(time) * second / 4) }
        stage.room.move(to: "hall")
        stage.desk.work(at: 3 * second)
        #expect(stage.desk.place == .asking(network("hall")))
    }

    @Test("Whoever answers the question himself after «Done» means that") func answersAfterDone() {
        let stage = Stage()
        stage.desk.use("en7")
        stage.desk.approve(.turnedOn, on: "en7")
        stage.room.move(to: "hall")
        stage.desk.answer(sends: false)
        stage.desk.work(at: 0)
        #expect(stage.desk.place == .refused(network("hall", false)))
    }
}

@Suite struct ClockDeskTests {
    /// What the card would follow.
    private func kind(_ desk: SystemDesk) -> String {
        switch desk.lead(at: 0) {
        case nil: "computer"
        case .some(.none): "last speed"
        case .speed: "device"
        case .network: "network"
        }
    }

    @Test("Turned on only in the network where somebody wants it, and only if that is soon known")
    func giving() {
        let stage = Stage([network("home", true), network("hall", true)])
        let desk = stage.desk
        desk.wantToSend(true)
        desk.use("en7")
        stage.room.move(to: "home")
        let old = stage.room
        // The engine has not changed to the other interface yet.
        desk.give(true, on: "en8")
        desk.work(at: 0)
        #expect(!desk.isGiving && !desk.takeRefusal() && !old.networks.contains(where: \.givesClock))
        desk.use("en8")
        desk.work(at: second)
        #expect(!desk.isGiving)
        stage.room.move(to: "hall")
        desk.work(at: 2 * second)
        #expect(desk.isGiving && desk.status.giving == .giving && !desk.takeRefusal())
        #expect(desk.networks == [network("home", true), network("hall", true, givesClock: true)])
        desk.give(false, on: "en8")
        desk.work(at: 3 * second)
        #expect(!desk.isGiving && desk.status.giving == .off)

        // There is no network. It says so once, and does not turn it on later somewhere else.
        stage.room.move(to: nil)
        desk.give(true, on: "en8")
        for time in 4...8 { desk.work(at: Int64(time) * second) }
        #expect(!desk.takeRefusal())
        desk.work(at: 9 * second)
        #expect(desk.takeRefusal() && !desk.takeRefusal())
        stage.room.move(to: "elsewhere")
        desk.work(at: 10 * second)
        #expect(!desk.isGiving)
    }

    @Test("Turned on, but nobody has allowed yet that anything goes out: it says that it does not work")
    func notAllowed() {
        let stage = Stage([network("home", givesClock: true)])
        stage.desk.wantToSend(true)
        stage.desk.use("en7")
        stage.room.move(to: "home")
        #expect(stage.desk.isGiving && stage.desk.status.giving == .impossible)
        stage.desk.answer(sends: true)
        #expect(stage.desk.status.giving == .giving)
        // Whoever only listens can give the clock all the same.
        stage.desk.answer(sends: false)
        #expect(stage.desk.status.giving == .impossible)
        stage.desk.wantToSend(false)
        #expect(stage.desk.status.giving == .giving)
    }

    @Test("Another clock counts first, then the device, then this computer") func order() {
        let stage = Stage(device: "two", [network("home", true, givesClock: true)])
        let desk = stage.desk
        desk.use("en7")
        let room = stage.room
        #expect(desk.status.source == .computer && kind(desk) == "computer")
        #expect(stage.until { desk.status == ClockStatus(source: .computer, device: .measuring) })
        #expect(stage.until { desk.status.source == .device })
        guard case .speed(let speed) = desk.lead(at: 0) else {
            Issue.record("Nobody follows the device")
            return
        }
        #expect(abs(speed - 10e-6) < 3e-6)
        // It is our own clock that comes back from the network, and it runs like the device.
        room.move(to: "home")
        room.change { $0.clock = .following(PretendedRoom.own) }
        #expect(desk.status == ClockStatus(source: .device, device: .fine, giving: .giving))
        #expect(kind(desk) == "device")
        // Another one.
        let reading = ClockEstimator.Clock(
            timestamp: 7, time: 9, frameDuration: ClockEstimator.Clock.nominal / (1 + 50e-6))
        room.change { ($0.otherClock, $0.clock, $0.reading) = (other, .following(other), reading) }
        #expect(desk.status == ClockStatus(source: .network, device: .fine, giving: .notNeeded))
        guard case .network(let name, let clock) = desk.lead(at: 0) else {
            Issue.record("Nobody follows the network")
            return
        }
        #expect(name == other && clock == reading)
        // It has not been heard for a moment, or it has gone. Our streams keep its speed, and the card too.
        room.change { $0.reading = nil }
        #expect(kind(desk) == "last speed")
        room.change { $0.clock = .lost(other) }
        #expect(kind(desk) == "device")
        desk.follow(nil)
        #expect(stage.until { kind(desk) == "last speed" })

        // Nothing but this computer, although we lead: then there is nobody to follow.
        room.change { ($0.otherClock, $0.clock) = (nil, .following(PretendedRoom.own)) }
        #expect(desk.status == ClockStatus(source: .computer, giving: .giving) && kind(desk) == "computer")
        desk.use(nil)
    }

    @Test("The device is only open as long as somebody has chosen it and needs it") func device() {
        let stage = Stage()
        let (desk, content) = (stage.desk, stage.outputs.content)
        desk.follow("two")
        usleep(300_000)
        #expect(content.openings.load(ordering: .relaxed) == 0)
        desk.use("en7")
        #expect(stage.until { content.openings.load(ordering: .relaxed) == 1 })
        desk.follow("gone")
        #expect(stage.until { desk.status.device == .missing })
        #expect(content.closings.load(ordering: .relaxed) == 1)
        desk.follow("two")
        #expect(stage.until { content.openings.load(ordering: .relaxed) == 2 })
        desk.use(nil)
        #expect(content.closings.load(ordering: .relaxed) == 2 && desk.followed == "two")
    }

    @Test("A list of devices never lets anybody wait") func list() {
        let outputs = PretendedOutputs()
        let list = DeviceList { outputs.all(for: .listening) }
        outputs.content.hangs.store(true, ordering: .relaxed)
        let begin = ContinuousClock.now
        for _ in 0..<1000 { #expect(list.devices.isEmpty) }
        #expect(ContinuousClock.now - begin < .seconds(1))
        outputs.content.hangs.store(false, ordering: .relaxed)
        #expect(Stage().until { list.devices == [SoundDevice(id: "two", name: "Interface")] })
        // Not again and again.
        #expect(outputs.content.questions.load(ordering: .relaxed) == 1)
    }

    @Test("The real cue says to the window what the player says") func cue() {
        let outputs = PretendedOutputs()
        let cue = SystemCue(CuePlayer(uid: nil, outputs), DeviceList { outputs.all(for: .listening) })
        #expect(cue.status == .noDevice && cue.chosen == nil && cue.volume == CueVolume.usual)
        #expect(CueVolume.range == CuePlayer.volumes)
        cue.choose("two")
        cue.volume = -10
        #expect(cue.status == .silent && cue.volume == -10)
        // Nothing is sent, so nothing is heard.
        cue.press(.sent, NetworkChannel(slot: 1, channel: 2)!)
        #expect(cue.status == .waiting)
        cue.release()
        cue.choose("gone")
        #expect(Stage().until { cue.status == .missing } && cue.volume == CueVolume.usual)
    }
}

/// Leading the clock of the card. How fast it should be has tests of its own.
@Suite struct SteeringTests {
    private static let speed = CardSteering.Source.speed(20e-6)

    /// `runs`: its clock goes on.
    private func run(_ bench: Bench, _ seconds: Double, runs: Bool = true) {
        for _ in 0..<Int(seconds * 4) {
            let now = bench.now
            if runs { bench.card.change { $0.clock = CardSteering.Point(frame: now / 20_833, time: now) } }
            bench.run(0.25)
        }
    }

    private func bench(version: Int? = 2, _ lead: CardSteering.Source? = speed) -> Bench {
        let bench = Bench()
        bench.card.change { $0.driver.version = version }
        bench.desk.change { $0.lead = lead }
        return bench
    }

    @Test("Once per second, and only as long as there is another clock") func leads() {
        let bench = bench()
        run(bench, 10)
        let first = bench.card.now
        #expect((7...10).contains(first.leads.count) && first.leads.allSatisfy { abs($0 - 20) < 1e-9 })
        #expect(bench.report.isCardLed && first.clockQuestions <= 11)
        // The clock of the network is only gone: it goes on as before, like our streams.
        bench.desk.change { $0.lead = CardSteering.Source.none }
        run(bench, 5)
        let second = bench.card.now
        #expect(second.leads.count >= first.leads.count + 4 && second.leads.last == first.leads.last)
        // Now there is only this computer. Nobody touches the card any more.
        bench.desk.change { $0.lead = nil }
        run(bench, 2)
        let third = bench.card.now
        run(bench, 5)
        #expect(bench.card.now.leads.count == third.leads.count && !bench.report.isCardLed)
        #expect(bench.card.now.clockQuestions == third.clockQuestions)
        // And what was there before does not count any more either.
        bench.desk.change { $0.lead = CardSteering.Source.none }
        run(bench, 5)
        #expect(bench.card.now.leads.count == third.leads.count)
    }

    @Test("An older driver is never even asked", arguments: [nil, 1] as [Int?]) func older(_ version: Int?) {
        let bench = bench(version: version)
        run(bench, 10)
        #expect(bench.card.now.clockQuestions == 0 && bench.card.now.leads.isEmpty && !bench.report.isCardLed)
        #expect(!bench.report.isCardOutdated)
    }

    @Test("Without another clock nobody asks for the card, and one that stands still is left alone")
    func alone() {
        let alone = bench(nil)
        run(alone, 10)
        #expect(alone.card.now.clockQuestions == 0 && alone.card.now.leads.isEmpty)
        let still = bench()
        still.card.change { $0.clock = CardSteering.Point(frame: 7, time: 7) }
        run(still, 10, runs: false)
        #expect(still.card.now.leads.isEmpty && !still.report.isCardLed)
        #expect(still.light != .orange(.cardFails(0)))
    }
}
