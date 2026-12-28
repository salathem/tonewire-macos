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

/// The clocks at an interface that does not exist. Nothing is sent, and nobody listens.
private final class PretendedRoom: ClockRoom {
    struct Content {
        var clock = NetworkClock.Status.searching
        var reading: ClockEstimator.Clock?
        /// `nil`: we are in no network.
        var here: String? = "home"
        var networks: Set<String>
        /// Somebody else already gives the clock.
        var other: PTPClock?
        var problem: NetworkProblem?
        var starts = 0
        var stops = 0
        var wakings = 0

        init(_ networks: Set<String>) { self.networks = networks }
    }
    static let own = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-01:0")!
    let interface: String
    let content: Mutex<Content>

    init(_ interface: String, _ networks: Set<String>) {
        self.interface = interface
        content = Mutex(Content(networks))
    }

    func change(_ change: (inout Content) -> Void) { content.withLock { change(&$0) } }
    var now: Content { content.withLock(\.self) }
    func start() { change { $0.starts += 1 } }
    func stop() { change { $0.stops += 1 } }
    func wakeUp() { change { $0.wakings += 1 } }
    var clock: NetworkClock.Status { now.clock }
    func reading(at _: Int64) -> ClockEstimator.Clock? { now.reading }
    var leader: NetworkClockLeader.Status {
        let now = now
        if let problem = now.problem { return now.networks.isEmpty ? .off : .problem(problem) }
        guard let here = now.here, now.networks.contains(here) else { return .off }
        return now.other.map { .following($0) } ?? .leading(Self.own)
    }
    func turnOn() -> Bool {
        content.withLock { content in content.here.map { _ = content.networks.insert($0) } != nil }
    }
    func turnOff() { change { content in content.here.map { _ = content.networks.remove($0) } } }
    var networks: Set<String> { now.networks }
    var canBeRemembered: Bool { true }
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
    /// All that were ever opened.
    final class Rooms: Sendable { let all = Mutex<[PretendedRoom]>([]) }
    let outputs = PretendedOutputs()
    let rooms = Rooms()
    let clocks: SystemClocks

    init(device: String? = nil, networks: Set<String> = []) {
        clocks = SystemClocks(
            AudioDeviceClock(uid: device, outputs), DeviceList { [outputs] in outputs.all(for: .pace) },
            networks
        ) { [rooms] interface, networks in
            let new = PretendedRoom(interface, networks)
            rooms.all.withLock { $0.append(new) }
            return new
        }
    }

    var room: PretendedRoom { rooms.all.withLock { $0.last! } }

    func until(_ isTrue: () -> Bool) -> Bool {
        let end = ContinuousClock.now + .seconds(15)
        while !isTrue() {
            guard ContinuousClock.now < end else { return false }
            usleep(5000)
        }
        return true
    }
}

private let second = FrameTime.second
private let other = PTPClock(announced: "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-02:0")!

@Suite struct ClockDeskTests {
    /// What the card would follow.
    private func kind(_ clocks: SystemClocks) -> String {
        switch clocks.lead(at: 0) {
        case nil: "computer"
        case .some(.none): "last speed"
        case .speed: "device"
        case .network: "network"
        }
    }

    @Test("One room per interface, and only as long as somebody needs it") func rooms() {
        let stage = Stage(networks: ["home"])
        let clocks = stage.clocks
        #expect(clocks.networks == ["home"] && !clocks.isGiving && kind(clocks) == "computer")
        clocks.use("en7")
        clocks.use("en7")
        #expect(stage.rooms.all.withLock(\.count) == 1)
        #expect(stage.room.now.starts == 1 && stage.room.now.stops == 0)
        #expect(clocks.isGiving && clocks.status.giving == .giving)
        clocks.wakeUp()
        let first = stage.room
        #expect(first.now.wakings == 1)
        // What it has learned goes on to the next one.
        first.change { $0.networks.insert("hall") }
        clocks.use("en8")
        #expect(first.now.stops == 1 && stage.room.interface == "en8")
        #expect(stage.room.networks == ["home", "hall"])
        clocks.use(nil)
        #expect(stage.room.now.stops == 1 && clocks.networks == ["home", "hall"] && !clocks.isGiving)
    }

    @Test("Turned on only in the network where somebody wants it, and only if that is soon known")
    func giving() {
        let stage = Stage()
        let clocks = stage.clocks
        clocks.use("en7")
        let old = stage.room
        // The engine has not changed to the other interface yet.
        clocks.give(true, on: "en8")
        clocks.work(at: 0)
        #expect(old.networks.isEmpty && !clocks.takeRefusal())
        clocks.use("en8")
        stage.room.change { $0.here = nil }
        clocks.work(at: second)
        #expect(stage.room.networks.isEmpty)
        stage.room.change { $0.here = "hall" }
        clocks.work(at: 2 * second)
        #expect(stage.room.networks == ["hall"] && old.networks.isEmpty && clocks.isGiving)
        #expect(!clocks.takeRefusal())

        clocks.give(false, on: "en8")
        clocks.work(at: 3 * second)
        #expect(stage.room.networks.isEmpty && !clocks.isGiving)

        // There is no network. It says so once, and does not turn it on later somewhere else.
        stage.room.change { $0.here = nil }
        clocks.give(true, on: "en8")
        for time in 4...8 { clocks.work(at: Int64(time) * second) }
        #expect(!clocks.takeRefusal())
        clocks.work(at: 9 * second)
        #expect(clocks.takeRefusal() && !clocks.takeRefusal())
        stage.room.change { $0.here = "elsewhere" }
        clocks.work(at: 10 * second)
        #expect(stage.room.networks.isEmpty && !clocks.isGiving)
    }

    @Test("Another clock counts first, then the device, then this computer") func order() {
        let stage = Stage(device: "two")
        let clocks = stage.clocks
        clocks.use("en7")
        let room = stage.room
        #expect(clocks.status.source == .computer && kind(clocks) == "computer")
        #expect(stage.until { clocks.status.source == .device })
        guard case .speed(let speed) = clocks.lead(at: 0) else {
            Issue.record("Nobody follows the device")
            return
        }
        #expect(abs(speed - 10e-6) < 3e-6)
        // It is our own clock that comes back from the network, and it runs like the device.
        room.change { ($0.networks, $0.clock) = (["home"], .following(PretendedRoom.own)) }
        #expect(clocks.status == ClockStatus(source: .device, device: .fine, giving: .giving))
        #expect(kind(clocks) == "device")
        // Another one.
        let reading = ClockEstimator.Clock(
            timestamp: 7, time: 9, frameDuration: ClockEstimator.Clock.nominal / (1 + 50e-6))
        room.change { ($0.other, $0.clock, $0.reading) = (other, .following(other), reading) }
        #expect(clocks.status == ClockStatus(source: .network, device: .fine, giving: .notNeeded))
        guard case .network(let name, let clock) = clocks.lead(at: 0) else {
            Issue.record("Nobody follows the network")
            return
        }
        #expect(name == other && clock == reading)
        // It has not been heard for a moment, or it has gone. Our streams keep its speed, and the card too.
        room.change { $0.reading = nil }
        #expect(kind(clocks) == "last speed")
        room.change { $0.clock = .lost(other) }
        #expect(kind(clocks) == "device")
        clocks.follow(nil)
        #expect(stage.until { kind(clocks) == "last speed" })

        // Nothing but this computer, although we lead: then there is nobody to follow.
        room.change { ($0.other, $0.clock) = (nil, .following(PretendedRoom.own)) }
        #expect(clocks.status == ClockStatus(source: .computer, giving: .giving))
        #expect(kind(clocks) == "computer")
        clocks.use(nil)
    }

    @Test("The device is only open as long as somebody has chosen it and needs it") func device() {
        let stage = Stage()
        let (clocks, content) = (stage.clocks, stage.outputs.content)
        clocks.follow("two")
        usleep(300_000)
        #expect(content.openings.load(ordering: .relaxed) == 0)
        clocks.use("en7")
        #expect(stage.until { content.openings.load(ordering: .relaxed) == 1 })
        clocks.follow("gone")
        #expect(stage.until { clocks.status.device == .missing })
        #expect(content.closings.load(ordering: .relaxed) == 1)
        clocks.follow("two")
        #expect(stage.until { content.openings.load(ordering: .relaxed) == 2 })
        clocks.use(nil)
        #expect(content.closings.load(ordering: .relaxed) == 2 && clocks.followed == "two")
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
        bench.clocks.change { $0.lead = lead }
        return bench
    }

    @Test("Once per second, and only as long as there is another clock") func leads() {
        let bench = bench()
        run(bench, 10)
        let first = bench.card.now
        #expect((7...10).contains(first.leads.count) && first.leads.allSatisfy { abs($0 - 20) < 1e-9 })
        #expect(bench.report.isCardLed && first.clockQuestions <= 11)
        // The clock of the network is only gone: it goes on as before, like our streams.
        bench.clocks.change { $0.lead = CardSteering.Source.none }
        run(bench, 5)
        let second = bench.card.now
        #expect(second.leads.count >= first.leads.count + 4 && second.leads.last == first.leads.last)
        // Now there is only this computer. Nobody touches the card any more.
        bench.clocks.change { $0.lead = nil }
        run(bench, 2)
        let third = bench.card.now
        run(bench, 5)
        #expect(bench.card.now.leads.count == third.leads.count && !bench.report.isCardLed)
        #expect(bench.card.now.clockQuestions == third.clockQuestions)
        // And what was there before does not count any more either.
        bench.clocks.change { $0.lead = CardSteering.Source.none }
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
