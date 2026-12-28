// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// Our real engine and our real driver, with an imitated Core Audio between them (Driver/Tests/StandIn). So
// this shows whether they fit together, without installing anything and without any audio device. The network
// only pretends, and nothing is sent.
//
//   CardTest <Tonewire.driver>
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
@testable import TonewireEngine
import TonewireNet

setvbuf(stdout, nil, _IOLBF, 0)
guard CommandLine.arguments.count == 2 else { exit(1) }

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

/// Plays into the card, like any program would. Every channel has a value of its own.
final class Music {
    static func value(_ channel: Int) -> Float { Float(channel + 1) / 100 }
    static var card: AudioObject? {
        AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, "org.tonewire.card")
    }
    private let device: AudioObject
    private let procedure: AudioDeviceIOProcID

    init() {
        guard let device = Self.card else { fatalError("There is no card") }
        var procedure: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procedure, device.id, nil) { _, _, _, output, _ in
            for buffer in UnsafeMutableAudioBufferListPointer(output) {
                let channels = Int(buffer.mNumberChannels)
                guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for i in 0..<Int(buffer.mDataByteSize) / 4 { samples[i] = Self.value(i % channels) }
            }
        }
        guard status == noErr, let procedure else { fatalError("It cannot be opened") }
        (self.device, self.procedure) = (device, procedure)
        check(AudioDeviceStart(device.id, procedure) == noErr, "It cannot be started")
    }

    func stop() {
        _ = AudioDeviceStop(device.id, procedure)
        _ = AudioDeviceDestroyIOProcID(device.id, procedure)
    }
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
    }))
func newEngine() -> Engine {
    let engine = Engine(store, Worker.Parts(card: card, openOutlet: network.open) { _, _ in true })
    engine.start()
    return engine
}
func setup(_ name: String, _ channels: Int) -> Setup {
    Setup(id: 7, name: name, channels: channels, interface: "en7", firstGroup: 0xEF45_0A01)
}
func nameOfCard() -> String? { Music.card?.thing(kAudioObjectPropertyName) as? String }

/// All channels have arrived, each of them in its place, and nothing else.
func expectSound(_ engine: Engine, _ channels: Int, line: Int = #line) {
    _ = engine.takeLevels()
    expect("\(channels) channels do not arrive: \(engine.report.light), \(engine.takeLevels())", line: line) {
        usleep(60_000)
        let levels = engine.takeLevels()
        return levels.count == channels && levels.indices.allSatisfy { levels[$0] == Music.value($0) }
    }
}

let engine = newEngine()
expect("The engine does not see the driver") { engine.report.cardName == "Tonewire" }
check(engine.report.light == .orange(.notSetUp) && engine.report.hasCard, "It is not set up yet")
check(standInBlocks() == 0, "It opens something although nobody has set it up")

try engine.change(to: setup("Hall", 2))
expect("It does not begin") { engine.report.light == .green }
check(questions.load(ordering: .relaxed) == 1, "It must ask once")
expect("The card does not get its name") { nameOfCard() == "Hall" && !store.hasNewName }
check(engine.report.programs.isEmpty, "Nobody plays")
check(standInBlocks() == 1, "It must open the back once, and nothing else")
print("ok: the first setup: it asks for permission, opens the back, and the card gets its name")

var music = Music()
expectSound(engine, 2)
expect("It does not see who plays") {
    engine.report.programs == [Program(process: getpid(), bundle: "com.example.program")]
}
expect("It does not hear anything") { engine.report.isSounding }
print("ok: a program plays, and both channels arrive in their place")

for channels in [8, 64, 16, 4] {
    try engine.change(to: setup("Hall", channels))
    expectSound(engine, channels)
    expect("It does not go on") { engine.report.light == .green && engine.report.cardName == "Hall" }
    check(standInBlocks() == 2, "Only the engine and the program are there")
}
print("ok: 8, 64, 16 and 4 channels while a program plays")

// Without a message and without a reason the engine must not touch the card.
let old = Music.card
standInRestart()
check(Music.card == nil, "The card is still there")
expect("The card does not come back") { Music.card != nil }
music = Music()
expectSound(engine, 4)
expect("It does not go on") { engine.report.light == .green }
check(standInBlocks() == 2, "Something from before is still open")
check(Music.card != old, "It should have another number")
print("ok: the audio system starts anew, and the engine opens the card again")

// A new name takes the card away from the program, but the engine at the back goes on.
let before = card.blocks
try engine.change(to: setup("Stage", 4))
expect("The card keeps its old name") { nameOfCard() == "Stage" }
music.stop()
music = Music()
expectSound(engine, 4)
expect("The new name is still open") { !store.hasNewName }
check(card.blocks > before, "No block came")
print("ok: a new name")

// The driver has another name and other channels than the setup, for example because it was installed anew.
engine.stop()
check(standInBlocks() == 1, "The engine has ended, but something is still open")
AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, TonewireCard.back)?
    .set(0x7463_6667, to: ["name": "Tonewire", "channels": 2] as CFDictionary)
expect("The driver does not change") { nameOfCard() == "Tonewire" }
music.stop()
music = Music()
let number = Music.card
let next = newEngine()
expectSound(next, 4)
sleep(3)
check(Music.card == number && nameOfCard() == "Tonewire", "Only a new setup may take the card away")
expect("It does not say which name the card has") { next.report.cardName == "Tonewire" }
check(next.report.light == .green, "\(next.report.light)")
print("ok: at any other time it only changes the channels, and never the name")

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
