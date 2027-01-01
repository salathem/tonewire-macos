// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Our real engine and our real driver, with an imitated Core Audio between them (Driver/Tests/StandIn). So
// this shows whether they fit together, without installing anything and without any audio device. The network
// only pretends, and nothing is sent.
//
//   CardTest <Tonewire.driver> shared       the driver trusts this program, so its sound comes without a
//                                           microphone
//   CardTest <Tonewire.driver> microphone   the driver as it is installed. It does not trust this program
//   CardTest <Tonewire.driver> chosen       the driver would trust it, but somebody wants the microphone
//
// 0: everything is right. 1: something is wrong. 3: it could have reached the real Core Audio, so it did
// nothing.
// Only App/test.sh starts it, because it locks it up first.
#if DEMO
import CoreAudio
@preconcurrency import Darwin
import Foundation
import StandIn
import Synchronization
@testable import TonewireAudio
import TonewireCore
@testable import TonewireEngine
import TonewireNet

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count == 3 else { exit(1) }
/// Nothing but the way of the sound may be different.
let isShared = CommandLine.arguments[2] == "shared"

// MARK: - Certainty

/// Ends the program if anything of Core Audio could be the real one.
func mustBeStandIn() {
    func refuse(_ why: String) -> Never {
        print("REFUSED: \(why)")
        exit(3)
    }
    // Every function that the engine takes from Core Audio must come from this program itself.
    let names = [
        "AudioObjectGetPropertyData", "AudioObjectGetPropertyDataSize", "AudioObjectSetPropertyData",
        "AudioObjectAddPropertyListenerBlock", "AudioObjectRemovePropertyListenerBlock",
        "AudioDeviceCreateIOProcIDWithBlock", "AudioDeviceDestroyIOProcID", "AudioDeviceStart",
        "AudioDeviceStop",
    ]
    let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
    let program = dlsym(UnsafeMutableRawPointer(bitPattern: -5), "standInStart")
    var ours = Dl_info()
    guard let program, dladdr(program, &ours) != 0 else { refuse("there is no stand-in") }
    for name in names {
        var info = Dl_info()
        guard let place = dlsym(everywhere, name), dladdr(place, &info) != 0, info.dli_fbase == ours.dli_fbase
        else { refuse("\(name) is not the imitated one") }
    }
    // And if one of them were the real one, it would not get out of here.
    typealias LookUp = @convention(c) (
        mach_port_t, UnsafePointer<CChar>, UnsafeMutablePointer<mach_port_t>
    ) -> kern_return_t
    guard let place = dlsym(everywhere, "bootstrap_look_up") else { refuse("nobody knows the services") }
    let lookUp = unsafeBitCast(place, to: LookUp.self)
    var directory = mach_port_t()
    task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &directory)
    for service in ["com.apple.audio.audiohald", "com.apple.audio.coreaudiod"] {
        var port = mach_port_t()
        guard lookUp(directory, service, &port) != KERN_SUCCESS else { refuse("\(service) can be reached") }
    }
}

mustBeStandIn()

let points = Atomic(0)
func check(_ isRight: Bool, _ what: String, line: Int = #line) {
    points.add(1, ordering: .relaxed)
    guard !isRight else { return }
    print("FAILED in main.swift line \(line): \(what)")
    exit(1)
}
func expect(_ what: String, line: Int = #line, _ isTrue: () -> Bool) {
    let end = HostClock.now + 10_000_000_000
    while !isTrue() {
        check(HostClock.now < end, what, line: line)
        usleep(5000)
    }
}

check(standInStart(CommandLine.arguments[1]), "The driver cannot be loaded")

// MARK: - Another program

/// Plays into the card and records from it, like any program could. Every channel that it plays has a value of
/// its own.
final class Music {
    static func value(_ channel: Int) -> Float { Float(channel + 1) / 100 }
    static var card: AudioObject? {
        AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, "org.tonewire.card")
    }

    /// The last sample of every input, as a bit pattern.
    private final class Heard: Sendable {
        let samples = InlineArray<64, Atomic<UInt32>> { _ in Atomic(0) }
        let channels = Atomic(0)
    }

    /// When it begins to sound, by the clock of the audio system. 0: it has not yet.
    private final class Beginning: Sendable {
        let isLoud = Atomic(true)
        let time = Atomic<Int64>(0)
    }

    private let device: AudioObject
    private let procedure: AudioDeviceIOProcID
    private let heard: Heard
    private let beginning: Beginning
    /// When the first frame is heard that is not silent.
    var began: Int64 { beginning.time.load(ordering: .relaxed) }
    func begin() { beginning.isLoud.store(true, ordering: .relaxed) }

    /// `isLoud`: otherwise it is silent until `begin`.
    init(isLoud: Bool = true) {
        let beginning = Beginning()
        beginning.isLoud.store(isLoud, ordering: .relaxed)
        guard let device = Self.card else { fatalError("There is no card") }
        var procedure: AudioDeviceIOProcID?
        let heard = Heard()
        let status = AudioDeviceCreateIOProcIDWithBlock(&procedure, device.id, nil) {
            _, input, _, output, time in
            let isLoud = beginning.isLoud.load(ordering: .relaxed)
            if isLoud, beginning.time.load(ordering: .relaxed) == 0 {
                beginning.time.store(HostClock.time(ofTicks: time.pointee.mHostTime), ordering: .relaxed)
            }
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                let channels = Int(buffer.mNumberChannels)
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<Int(buffer.mDataByteSize) / 4 {
                    samples[i] = isLoud ? Self.value(i % channels) : 0
                }
            }
            let buffer = input.pointee.mBuffers
            guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = Int(buffer.mNumberChannels)
            let last = Int(buffer.mDataByteSize) / 4 - channels
            for i in 0..<channels { heard.samples[i].store(samples[last + i].bitPattern, ordering: .relaxed) }
            heard.channels.store(channels, ordering: .relaxed)
        }
        guard status == noErr, let procedure else { fatalError("It cannot be opened") }
        (self.device, self.procedure, self.heard, self.beginning) = (device, procedure, heard, beginning)
        check(AudioDeviceStart(device.id, procedure) == noErr, "It cannot be started")
    }

    /// What is at the inputs of the card right now.
    var inputs: [Float] {
        (0..<heard.channels.load(ordering: .relaxed)).map {
            Float(bitPattern: heard.samples[$0].load(ordering: .relaxed))
        }
    }

    func stop() {
        _ = AudioDeviceStop(device.id, procedure)
        _ = AudioDeviceDestroyIOProcID(device.id, procedure)
    }
}

/// Streams from a network that does not exist. Every channel of every slot has a value of its own.
final class Tones: StreamInlet {
    static func value(_ slot: Int, _ channel: Int) -> Float { -Float(slot * 8 + channel + 1) / 200 }
    private let wanted = Mutex<[WantedStream]>([])
    private let isClosing = Atomic(false)

    init(_ fromNetwork: StreamInputs) {
        Thread.detachNewThread { [self] in
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: 48)
            var time = HostClock.now
            while !isClosing.load(ordering: .relaxed) {
                let streams = wanted.withLock(\.self)
                func write(_ buffer: NetworkToCard, _ indices: Range<Int>, _ timeline: Int) {
                    let ring = buffer.bridge.ring
                    guard ring.begin(frames: 48, time: time, now: HostClock.now) else { return }
                    for index in indices {
                        let (slot, channel) = (index / 8, index % 8)
                        guard streams.contains(where: { stream in
                            stream.slot == slot && channel < stream.expected.channels
                                && stream.timeline == timeline
                        })
                        else {
                            ring.writeSilence(index - indices.lowerBound)
                            continue
                        }
                        samples.update(repeating: Self.value(slot, channel), count: 48)
                        ring.write(index - indices.lowerBound, from: samples, stride: 1)
                    }
                    ring.end()
                }
                for timeline in Set(streams.map(\.timeline)) {
                    write(fromNetwork.shared(timeline), 0..<64, timeline)
                }
                for one in streams {
                    write(fromNetwork.alone(one.slot), one.slot * 8..<one.slot * 8 + 8, one.timeline)
                }
                time += 1_000_000
                mach_wait_until(HostClock.ticks(at: time + 1_000_000))
            }
            samples.deallocate()
        }
    }

    func set(_: [Receiver.Timing]) {}
    func want(_ streams: [WantedStream]) { wanted.withLock { $0 = streams } }
    func stop() { isClosing.store(true, ordering: .relaxed) }
    var status: [Int: ReceptionStatus] {
        Dictionary(uniqueKeysWithValues: wanted.withLock(\.self).map {
            ($0.slot, ReceptionStatus(stream: StreamStatus(state: .playing)))
        })
    }
    func takePeak(of channel: NetworkChannel) -> Float { 0 }
}

// MARK: - The engine

let folder = URL.temporaryDirectory.appending(path: "tonewire-card-\(UUID().uuidString)")
let store = SetupStore(folder: folder)
let network = PretendedNetwork()
network.change { ($0.clock, $0.listensFor) = (PretendedNetwork.clock, 0) }
/// Nobody asks the user: the answer is always the same.
let permission = Mutex(CardState.Permission.undecided)
let questions = Atomic(0)
let card = TonewireCard(TonewireCard.Access(
    permission: { permission.withLock(\.self) },
    ask: { answered in
        questions.add(1, ordering: .relaxed)
        permission.withLock { $0 = .granted }
        answered()
    }), usesMicrophone: CommandLine.arguments[2] == "chosen")
/// What the card should follow. It does not exist either.
let desk = PretendedDesk()
func newEngine() -> Engine {
    let engine = Engine(
        store,
        Worker.Parts(
            card: card, openOutlet: network.open, openInlet: { _, fromNetwork in Tones(fromNetwork) },
            openSearch: network.search, flows: { _, _ in true }, desk: desk))
    engine.start()
    return engine
}
func setup(_ name: String, _ channels: Int, sends: Bool = true) -> Setup {
    Setup(id: 7, name: name, channels: channels, interface: "en7", firstGroup: 0xEF45_0A01, sends: sends)
}
func nameOfCard() -> String? { Music.card?.thing(kAudioObjectPropertyName) as? String }

/// What the driver itself says about its clock. Not a number: nothing.
func clockOfDriver(_ what: String) -> Double {
    let back = AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, TonewireCard.back)
    let clock = back?.thing(0x7463_6C6B) as? [String: Any]
    return (clock?[what] as? NSNumber)?.doubleValue ?? .nan
}

/// All channels have arrived, each of them in its place, and nothing else.
func expectSound(_ engine: Engine, _ channels: Int, line: Int = #line) {
    _ = engine.takeLevels()
    expect("\(channels) channels do not arrive: \(engine.report.light), \(engine.takeLevels())", line: line) {
        usleep(60_000)
        let levels = engine.takeLevels()
        return levels.count == channels && levels.indices.allSatisfy { levels[$0] == Music.value($0) }
    }
}

/// At the inputs of the card are exactly the streams that somebody has chosen, each on its own inputs, and
/// silence everywhere else.
func expectInputs(_ engine: Engine, _ music: Music, line: Int = #line) {
    let wish = engine.incoming
    var expected = [Float](repeating: 0, count: engine.setup?.channels ?? 0)
    for stream in wish.streams {
        for (channel, input) in stream.inputs.enumerated() where input <= expected.count {
            expected[input - 1] = Tones.value(stream.slot, channel)
        }
    }
    expect("The inputs are \(music.inputs) instead of \(expected), \(engine.report.incoming)", line: line) {
        let inputs = music.inputs
        return inputs.count == expected.count && zip(inputs, expected).allSatisfy { abs($0 - $1) < 1e-4 }
    }
}

func add(_ engine: Engine, _ number: Int, _ channels: Int) throws {
    try engine.add(
        "Stream \(number)", group: "239.69.60.\(number)", port: 5004, format: .l24, channels: channels)
}

@Sendable func back() -> AudioObject? {
    AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, TonewireCard.back)
}
let share: AudioObjectPropertySelector = 0x7473_6872
/// What the driver says about the shared memory.
func sharing(_ what: String) -> Any? { (back()?.thing(share) as? [String: Any])?[what] }
/// So many blocks are open at the card and at the back, if the engine takes what programs play. Without a
/// microphone it opens none for that.
func areOpen(_ blocks: Int) -> Bool { standInBlocks() == blocks - (isShared ? 1 : 0) }

let way: SoundWay = switch CommandLine.arguments[2] {
case "shared": .shared
case "chosen": .microphone(.chosen)
default: .microphone(.refused("the sound card has no certain signature"))
}

/// What the sender would do: it takes a millisecond after the other. After two seconds the music begins. The
/// result is how late the card says that the sound was, how late it really was, both in milliseconds, and how
/// often it was missing.
func send(
    _ toNetwork: CardToNetwork, _ music: Music
) -> (delay: Double, real: Double, dropouts: Int, last: Float) {
    let seconds = 5
    let room = UnsafeMutablePointer<Float>.allocate(capacity: 48)
    defer { room.deallocate() }
    var (time, dropouts, heard) = (HostClock.now, 0, Int64(0))
    for millisecond in 0..<seconds * 1000 {
        // Until then it looks how much it needs.
        if millisecond == 2000 {
            dropouts = toNetwork.status.dropouts
            music.begin()
        }
        mach_wait_until(HostClock.ticks(at: time + 1_000_000))
        guard toNetwork.bridge.beginReading() else { fatalError("Somebody else reads") }
        toNetwork.bridge.find(frames: 48, at: time, now: HostClock.now)
        toNetwork.bridge.read(0, into: room, stride: 1)
        toNetwork.bridge.endReading()
        if heard == 0, let first = (0..<48).first(where: { room[$0] > Music.value(0) / 2 }) {
            heard = time + Int64(first) * 1_000_000 / 48
        }
        time += 1_000_000
    }
    let status = toNetwork.status
    let real = Double(heard - music.began) / 1e6
    return (Double(status.delay ?? -1) / 1e6, real, status.dropouts - dropouts, room[47])
}

/// Only the card and the way of the sound, without an engine. Both ways should take as long as somebody
/// wants, and nothing may be missing.
func measure(_ milliseconds: Double, frames: Int) throws {
    let music = Music(isLoud: false)
    let toNetwork = CardToNetwork(rate: 48_000, channels: 2)!
    toNetwork.isMinimumExact = true
    toNetwork.minimumDelay = Int64(milliseconds * 1e6) - 1_000_000
    toNetwork.connect(0, to: NetworkChannel(slot: 0, channel: 0)!)
    _ = card.look()
    // If the driver refuses it, the next attempt takes the microphone.
    do { try card.open(channels: 2, frames: frames, into: toNetwork) } catch {
        check(card.look().way == way, "It takes another way: \(card.look().way)")
        try card.open(channels: 2, frames: frames, into: toNetwork)
    }
    let (delay, real, dropouts, last) = send(toNetwork, music)
    card.close(.toNetwork)
    music.stop()
    let measured = (real + 1).formatted(.number.precision(.fractionLength(2)))
    print("    \(milliseconds) ms with blocks of \(frames): \(measured) ms, \(dropouts) dropouts")
    check(abs(last - Music.value(0)) < 1e-4, "Something else comes: \(last)")
    // What it says is true, whichever way the sound has come. A millisecond more is the packet.
    check(abs(real - delay) < 0.1, "It takes \(real + 1) ms, and not \(delay + 1)")
    // The imitated audio system has no real-time threads, and its blocks always have 512 frames.
    guard isShared else { return }
    check(abs(delay + 1 - milliseconds) < 0.1 && dropouts == 0, "It takes longer, or breaks off")
}

/// The memory ends again and again, as if the driver had died. It goes on, and if that does not help, it takes
/// the microphone.
@MainActor func withoutMicrophone(_ engine: Engine) throws {
    check(engine.report.way == .shared, "It does not begin without a microphone")
    for _ in 0..<2 {
        let blocks = card.blocks(.toNetwork)
        _ = back()?.set(share, to: ["end": true] as CFDictionary)
        check(sharing("open") as? Bool == false, "It does not end")
        expect("It does not notice that nothing comes any more") { sharing("open") as? Bool == true }
        expectSound(engine, 32)
        expect("No blocks") { card.blocks(.toNetwork) > blocks + 10 }
        check(engine.report.way == .shared && questions.load(ordering: .relaxed) == 0, "It gives up too soon")
        sleep(1)
    }
    print("ok: the shared memory ends, and two seconds later there is a new one")

    permission.withLock { $0 = .undecided }
    let isOver = Atomic(false)
    Thread.detachNewThread {
        while !isOver.load(ordering: .relaxed) {
            _ = back()?.set(share, to: ["end": true] as CFDictionary)
            usleep(20_000)
        }
    }
    expect("It does not take the other way: \(engine.report)") {
        if case .microphone = engine.report.way { true } else { false }
    }
    expectSound(engine, 32)
    check(questions.load(ordering: .relaxed) == 1 && engine.report.light == .green, "\(engine.report.light)")
    isOver.store(true, ordering: .relaxed)
    print("ok: nothing ever comes into the shared memory: it asks for the microphone, and everything goes on")

    // After a restart of the audio system there may be another driver. So it tries it once more.
    standInRestart()
    expect("The card does not come back") { Music.card != nil }
    music = Music()
    expectSound(engine, 32)
    check(engine.report.way == .shared, "It never tries it again")
    print("ok: after a restart of the audio system it tries again without a microphone")
}

check(card.look().driver?.version == 3, "The driver is another one")
for (milliseconds, frames) in isShared ? [(3, 32), (5, 64), (10, 128), (20, 256)] : [(50, 512)] {
    permission.withLock { $0 = .granted }
    try measure(Double(milliseconds), frames: frames)
    permission.withLock { $0 = .undecided }
}
check(standInBlocks() == 0, "Something is still open")
print("ok: the sound takes as long as somebody wants")

let engine = newEngine()
expect("The engine does not see the driver") { engine.report.cardName == "Tonewire" }
check(engine.report.light == .orange(.notSetUp) && engine.report.hasCard, "It is not set up yet")
check(standInBlocks() == 0, "It opens something although nobody has set it up")

try engine.change(to: setup("Hall", 2))
expect("It does not begin") { engine.report.light == .green }
check(questions.load(ordering: .relaxed) == (isShared ? 0 : 1), "It must ask once, or never")
check(engine.report.way == way, "The sound comes another way: \(String(describing: engine.report.way))")
check(sharing("open") as? Bool == isShared, "The card does not share its sound, or it does without reason")
expect("The card does not get its name") { nameOfCard() == "Hall" && !store.hasNewName }
check(engine.report.programs.isEmpty && !engine.report.isCardOutdated, "Nobody plays, and the driver is new")
check(areOpen(1), "It must open the back once, or nothing at all")
print("ok: the first setup: \(isShared ? "nobody is asked" : "it asks once"), and the card gets its name")

var music = Music()
expectSound(engine, 2)
expect("It does not see who plays") {
    engine.report.programs == [Program(process: getpid(), bundle: "com.example.program")]
}
expect("It does not hear anything") { engine.report.isSounding }
expectInputs(engine, music)
check(areOpen(2), "Nobody wants anything from the network, but the inputs are open")
print("ok: a program plays, and both channels arrive in their place")

for channels in [8, 64, 16, 4] {
    try engine.change(to: setup("Hall", channels))
    expectSound(engine, channels)
    expect("It does not go on") { engine.report.light == .green && engine.report.cardName == "Hall" }
    check(areOpen(2), "Only the engine and the program are there")
}
print("ok: 8, 64, 16 and 4 channels while a program plays")

// Both ways at the same time. What goes out does not notice what comes in.
let before = card.blocks(.toNetwork)
try add(engine, 1, 2)
expectInputs(engine, music)
check(areOpen(3) && card.blocks(.toNetwork) > before, "Both sides must be open")
try add(engine, 2, 1)
expectInputs(engine, music)
expectSound(engine, 4)
check(engine.report.incoming.map(\.state) == [.playing, .playing], "\(engine.report.incoming)")
// What goes out ends here, so only what comes in can be measured.
expect("Nobody says how late it is: \(engine.report)") {
    engine.report.incoming.allSatisfy {
        (1...100).contains(($0.delay ?? 0) / 1_000_000) && $0.leastReserve != nil
    }
}
// One of them gets a delay of its own, and later the usual one again. The other one lies where it was.
try engine.change(delay: 60, of: 0)
expect("It has no delay of its own") { (engine.report.incoming[0].delay ?? 0) >= 60_000_000 }
expectInputs(engine, music)
try engine.change(delay: nil, of: 0)
expect("It keeps its own delay") { (engine.report.incoming[0].delay ?? .max) < 60_000_000 }
expectInputs(engine, music)
print("ok: a stream lies on inputs 1 and 2, another one on 3, and the program plays on")

// A shorter delay needs shorter blocks. Nothing else begins anew for that.
check(standInWantedFrames() == 128, "Blocks of \(standInWantedFrames()) for 10 ms")
for (delay, frames) in [(3, 32), (50, 256), (10, 128)] {
    var new = engine.setup!
    (new.sendDelay, new.receiveDelay) = (delay, delay)
    try engine.change(to: new)
    expect("No blocks of \(frames) for \(delay) ms") { standInWantedFrames() == frames }
    expectInputs(engine, music)
    expectSound(engine, 4)
    check(areOpen(3) && engine.report.light == .green, "\(engine.report.light)")
}
print("ok: other delays, with blocks that fit")

// All 64 inputs, in eight streams with eight channels.
try engine.remove(0)
try engine.remove(1)
expectInputs(engine, music)
expect("The inputs are still open, but nobody needs them") { areOpen(2) }
try engine.change(to: setup("Hall", 64))
for number in 1...8 { try add(engine, number, 8) }
expectInputs(engine, music)
expectSound(engine, 64)
// The one in the middle goes, and nobody else moves.
try engine.remove(3)
expectInputs(engine, music)
check(engine.incoming.streams.count == 7 && music.inputs[24...31].allSatisfy { $0 == 0 }, "\(music.inputs)")
print("ok: 64 channels in both directions, and one stream in the middle goes")

// The card runs as fast as a network, 100 millionths faster than this computer. Everything plays on.
check(card.look().driver?.version == 3 && card.clock() != nil, "The driver does not say where its clock is")
check(!engine.report.isCardLed && clockOfDriver("led") == 0, "Somebody leads the card although nobody should")
let beginning = HostClock.now
let ahead = 100.0
/// Frame 0 of the network was at `beginning`. It is asked anew every time, like a real one.
func networkClock() -> CardSteering.Source {
    let duration = ClockEstimator.Clock.nominal / (1 + ahead / 1e6)
    let frames = (Double(HostClock.now - beginning) / duration).rounded()
    return .network(PretendedNetwork.clock, ClockEstimator.Clock(
        timestamp: UInt32(frames), time: beginning + Int64(frames * duration), frameDuration: duration))
}
func lead(_ seconds: Double, _ source: () -> CardSteering.Source?) {
    let end = HostClock.now + Int64(seconds * 1e9)
    while HostClock.now < end {
        let new = source()
        desk.change { $0.lead = new }
        usleep(100_000)
    }
}
// It takes two looks until somebody trusts its clock, and then more than three seconds to get faster.
lead(8, networkClock)
check(engine.report.isCardLed && clockOfDriver("led") == 1, "Nobody leads the card")
// It gets faster only gently, and then has to catch up with that.
check((ahead - 1...ahead + 30).contains(clockOfDriver("now")), "It is \(clockOfDriver("now")) millionths faster")
lead(16, networkClock)
check(abs(clockOfDriver("now") - ahead) < 10, "It runs \(clockOfDriver("now")) millionths faster")
/// How far the card has gone away from the network meanwhile, in microseconds.
func distance() -> Double {
    let point = card.clock()!
    return (Double(point.time - beginning) * (1 + ahead / 1e6) / 1e9 - Double(point.frame) / 48_000) * 1e6
}
let place = distance()
lead(8, networkClock)
let drift = abs(distance() - place)
// Without anybody who leads it, that would be 800.
check(drift < 60, "In eight seconds it has gone away by \(drift) microseconds")
expectSound(engine, 64)
expectInputs(engine, music)
check(engine.report.light == .green, "\(engine.report.light)")
// Nobody leads it any more. It goes back by itself, and nobody notices that either.
desk.change { $0.lead = nil }
expect("Somebody still leads it") { !engine.report.isCardLed }
sleep(9)
expect("It does not go back: \(clockOfDriver("now"))") {
    clockOfDriver("now") == 0 && clockOfDriver("led") == 0
}
expectSound(engine, 64)
expectInputs(engine, music)
print("ok: the card follows a network, \(Int(drift.rounded())) microseconds beside it, and goes back again")

// Fewer channels than the streams need, while everything plays.
try engine.change(to: setup("Hall", 16))
expectInputs(engine, music)
expectSound(engine, 16)
check(engine.report.incoming.last?.state == .tooFewInputs(0), "\(engine.report.incoming)")
try engine.change(to: setup("Hall", 64))
expectInputs(engine, music)
print("ok: with fewer channels some have no place, and with more of them they are back")

// Without a message and without a reason the engine must not touch the card.
let old = Music.card
standInRestart()
check(Music.card == nil, "The card is still there")
expect("The card does not come back") { Music.card != nil }
music = Music()
expectSound(engine, 64)
expectInputs(engine, music)
expect("It does not go on") { engine.report.light == .green }
check(areOpen(3), "Something from before is still open")
check(engine.report.way == way, "It takes another way after that")
check(Music.card != old, "It should have another number")
print("ok: the audio system starts anew, and the engine opens both sides again")

// A new name takes the card away from the program, but the engine at the back goes on.
let played = card.blocks(.fromNetwork)
try engine.change(to: setup("Stage", 64))
expect("The card keeps its old name") { nameOfCard() == "Stage" }
music.stop()
music = Music()
expectSound(engine, 64)
expectInputs(engine, music)
expect("The new name is still open") { !store.hasNewName }
check(card.blocks(.fromNetwork) > played, "No block went to the inputs")
print("ok: a new name")

// Nothing goes out any more. Then it needs no permission either.
permission.withLock { $0 = .undecided }
try engine.change(to: setup("Stage", 64, sends: false))
expect("It does not listen") { engine.report.light == .green && !engine.report.isSending }
expectInputs(engine, music)
let asked = questions.load(ordering: .relaxed)
check(standInBlocks() == 2 && asked == (isShared ? 0 : 1), "It takes sound although it must not")
check(sharing("open") as? Bool == false, "The card still shares its sound, although nobody wants it")
check(network.now.open.isEmpty, "Something still goes out")
print("ok: it only listens, and asks for nothing")

// The driver has another name and other channels than the setup, for example because it was installed anew.
engine.stop()
check(standInBlocks() == 1, "The engine has ended, but something is still open")
permission.withLock { $0 = .granted }
AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, TonewireCard.back)?
    .set(0x7463_6667, to: ["name": "Tonewire", "channels": 2] as CFDictionary)
expect("The driver does not change") { nameOfCard() == "Tonewire" }
try store.save(setup("Stage", 32))
music.stop()
music = Music()
let number = Music.card
let next = newEngine()
expectSound(next, 32)
expectInputs(next, music)
sleep(3)
check(Music.card == number && nameOfCard() == "Tonewire", "Only a new setup may take the card away")
expect("It does not say which name the card has") { next.report.cardName == "Tonewire" }
check(next.report.light == .green, "\(next.report.light)")
print("ok: at any other time it only changes the channels, and never the name. The streams are still there")

if isShared { try withoutMicrophone(next) }

music.stop()
expect("It does not notice that nobody plays any more") {
    next.report.programs.isEmpty && !next.report.isSounding
}
next.stop()
check(standInBlocks() == 0, "Something is still open")
check(standInMistake() == nil, standInMistake().map { String(cString: $0) } ?? "")
mustBeStandIn()
try? FileManager.default.removeItem(at: folder)
print("ok: the engine and the driver fit together, \(points.load(ordering: .relaxed)) checks")
exit(0)
#endif
