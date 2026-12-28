// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireCore
@testable import TonewireNet

/// Waits until it is true. `false`: it took too long.
private func until(_ seconds: Double = 8, _ isTrue: () -> Bool) async -> Bool {
    let end = HostClock.now + Int64(seconds * 1e9)
    while !isTrue() {
        if HostClock.now > end { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

/// SPEC section 7: following a sound card. In real time, and only with cards that do not exist.
@Suite(.serialized) struct AudioDeviceClockTests {
    private let cards = PretendedDevices([
        "one": PretendedDevices.Card(name: "Interface"),
        "two": PretendedDevices.Card(name: "Headphones", rate: 48_000, millionths: 30),
    ])

    private func millionths(_ clock: AudioDeviceClock) -> Double? {
        if case .following(let millionths) = clock.status { millionths } else { nil }
    }

    @Test("Nobody has chosen a card: it opens none") func nothingByItself() async {
        let clock = AudioDeviceClock(uid: nil, cards)
        #expect(clock.status == .off && clock.speed == nil && clock.chosen == nil)
        clock.start()
        await pause(0.5)
        #expect(clock.status == .off && clock.speed == nil && cards.openCount == 0)
        clock.stop()
        #expect(cards.all(for: .pace).map(\.name).sorted() == ["Headphones", "Interface"])
    }

    /// With the values of a real card: it runs differently at 44.1 and at 48 kHz.
    @Test("Follows a card, also when its rate changes") func follows() async throws {
        let clock = AudioDeviceClock(uid: "one", cards)
        clock.start()
        #expect(await until(1) { clock.status == .measuring })
        #expect(clock.speed == nil)
        #expect(await until { clock.speed != nil })
        await pause(6)
        let first = try #require(clock.speed) * 1e6
        let shown = try #require(millionths(clock))
        #expect(abs(first + 9.3) < 1 && abs(shown + 9.3) < 1, "\(first) \(shown)")
        // At another rate the old value must not count for a moment longer.
        cards.change("one") { ($0.rate, $0.millionths) = (48_000, -17.6) }
        #expect(await until(0.6) { clock.speed == nil })
        #expect(await until(1) { clock.status == .measuring })
        #expect(await until { clock.speed != nil })
        let second = try #require(clock.speed) * 1e6
        #expect(abs(second + 17.6) < 2)
        await pause(6)
        let third = try #require(clock.speed) * 1e6
        print("""
            A pretended card with -9.3 millionths at 44.1 kHz is read as \(first.text(2)), and with -17.6 at \
            48 kHz as \(second.text(2)) at once and \(third.text(2)) after ten seconds
            """)
        #expect(abs(third + 17.6) < 1 && cards.openCount == 1 && cards.inUse == 1)
        clock.stop()
        #expect(cards.inUse == 0 && clock.status == .off && clock.speed == nil && clock.chosen == "one")
    }

    @Test("Unplugged, stuck, refused, and back again") func goesOnByItself() async {
        cards.change("one") { $0.isThere = false }
        let clock = AudioDeviceClock(uid: "one", cards)
        clock.start()
        #expect(await until(1) { clock.status == .missing })
        cards.change("one") { $0.isThere = true }
        #expect(await until { millionths(clock) != nil })
        cards.change("one") { $0.isThere = false }
        #expect(await until(1) { clock.status == .missing && clock.speed == nil })
        #expect(cards.inUse == 0)
        cards.change("one") { ($0.isThere, $0.isStuck) = (true, true) }
        // Nothing comes from it. It is let go, and tried again.
        #expect(await until { cards.openCount >= 3 })
        #expect(clock.speed == nil)
        cards.change("one") { $0.error = -50 }
        #expect(await until { clock.status == .problem(-50) })
        cards.change("one") { ($0.isStuck, $0.error) = (false, 0) }
        #expect(await until(9) { millionths(clock) != nil })
        clock.stop()
        #expect(cards.inUse == 0)
    }

    @Test("Another card, or none") func choosing() async throws {
        let clock = AudioDeviceClock(uid: "one", cards)
        clock.start()
        #expect(await until { clock.speed != nil })
        clock.choose("two")
        #expect(await until(0.5) { clock.speed == nil && cards.inUse == 1 && cards.openCount == 2 })
        #expect(await until { clock.speed != nil })
        let speed = try #require(clock.speed) * 1e6
        #expect(abs(speed - 30) < 3 && clock.chosen == "two")
        clock.choose(nil)
        #expect(await until(0.5) { clock.status == .off && clock.speed == nil && cards.inUse == 0 })
        clock.start()
        clock.stop()
        clock.stop()
        // Whoever only lets go of it does not leave a card running.
        do {
            let other = AudioDeviceClock(uid: "two", cards)
            other.start()
            #expect(await until(1) { cards.inUse == 1 })
        }
        #expect(await until(1) { cards.inUse == 0 })
    }

    /// Twenty clocks that already know the speed of a card, all at another moment of their work. Everything
    /// about the cards takes long, so whatever still comes from the old one comes late.
    @Test("Another card: never the speed or the state of the old one") func neverTheOldOne() async {
        let slow = PretendedDevices([
            "one": PretendedDevices.Card(name: "Interface", hangsFor: 0.15, rateTakes: 0.08),
            "two": PretendedDevices.Card(name: "Headphones", rate: 48_000, millionths: 30, hangsFor: 0.15),
        ])
        await withTaskGroup { group in
            for i in 0..<20 {
                group.addTask {
                    let clock = AudioDeviceClock(uid: "one", slow)
                    clock.start()
                    #expect(await until(12) { clock.speed != nil })
                    await pause(Double(i) * 0.013)
                    // The same one again: nothing happens.
                    clock.choose("one")
                    #expect(clock.speed != nil && clock.status != .measuring)
                    clock.choose("two")
                    let end = HostClock.now + FrameTime.second
                    var wrong = 0
                    while HostClock.now < end {
                        // It takes four seconds until anything can be known about the new one.
                        if clock.speed != nil || clock.status != .measuring { wrong += 1 }
                        await pause(0.001)
                    }
                    #expect(wrong == 0, "clock \(i)")
                    clock.stop()
                }
            }
        }
        #expect(slow.inUse == 0 && slow.openCount == 40)
    }

    @Test("Twenty times back and forth, and then the right one") func backAndForth() async throws {
        let clock = AudioDeviceClock(uid: "one", cards)
        clock.start()
        #expect(await until { clock.speed != nil })
        for i in 0..<20 {
            let (card, right) = i.isMultiple(of: 2) ? ("two", 30.0) : ("one", -9.3)
            clock.choose(card)
            for wait in [0, Double(i % 5) * 0.03] {
                await pause(wait)
                // If it comes back so soon that nobody has let go of it yet, its speed is still known.
                let speed = clock.speed.map { $0 * 1e6 } ?? right
                #expect(abs(speed - right) < 3 && abs((millionths(clock) ?? right) - right) < 3, "\(i)")
            }
        }
        #expect(await until { clock.speed != nil })
        let speed = try #require(clock.speed) * 1e6
        #expect(clock.chosen == "one" && abs(speed + 9.3) < 3)
        clock.choose(nil)
        #expect(clock.speed == nil && clock.status == .off)
        clock.stop()
        // Without anybody running it there is nothing to measure either.
        clock.choose("two")
        #expect(clock.status == .off && cards.inUse == 0)
    }

    @Test("Architecture: asking for the speed takes no memory") func neverAllocates() async {
        let clock = AudioDeviceClock(uid: "two", cards)
        let source: any PaceSource = clock
        clock.start()
        #expect(await until { clock.speed != nil })
        var sum = 0.0
        #expect(AllocationCounter.count { for _ in 0..<1000 { sum += source.speed ?? 1 } } == 0)
        #expect(sum < 1)
        let beats = Beats()
        #expect(AllocationCounter.count { for i in 0..<2000 { beats.note(frame: Double(i), ticks: 5) } } == 0)
        // Nobody has read them, so the newest ones are lost, and nothing else.
        var count = 0
        while let next = beats.next() {
            #expect(next.frame == Double(count))
            count += 1
        }
        #expect(count == 512)
        clock.stop()
    }

    // MARK: What counts

    @Test("A network clock counts more than a card, unless it is our own") func whatCounts() throws {
        let theirs = try #require(PTPClock(identity: TestClock.identity + 1, domain: 0))
        let ours = try #require(PTPClock(identity: TestClock.identity + 2, domain: 0))
        let device = AudioDeviceClock.Status.following(millionths: 3)
        #expect(CurrentPace(clock: .following(theirs), device: device) == .network(theirs))
        let giving = CurrentPace(clock: .following(theirs), leader: .following(theirs), device: device)
        #expect(giving == .network(theirs))
        #expect(CurrentPace(clock: .following(ours), leader: .leading(ours), device: device) == .device)
        #expect(CurrentPace(clock: .following(ours), leader: .leading(ours)) == .computer)
        #expect(CurrentPace(clock: .lost(theirs), device: device) == .device)
        for status in [.off, .missing, .measuring, .problem(1)] as [AudioDeviceClock.Status] {
            #expect(CurrentPace(clock: .searching, device: status) == .computer)
        }
    }

    // MARK: Safety

    /// This looks into the source, because a test must never open a real card to find out.
    @Test("Only one file opens cards, it changes nothing about them, and no test uses it")
    func onlyOneFile() throws {
        let here = URL(filePath: #filePath).deletingLastPathComponent()
        func code(_ folder: String) throws -> [String: String] {
            let folder = here.appending(path: folder).standardizedFileURL
            let files = try FileManager.default
                .contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            return Dictionary(uniqueKeysWithValues: try files.map { file in
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                return (file.deletingPathExtension().lastPathComponent, lines.joined(separator: "\n"))
            })
        }
        var library: [String: String] = [:]
        for part in ["Audio", "Net", "Core"] {
            library.merge(try code("../../Sources/Tonewire\(part)")) { one, _ in one }
        }
        let opening =
            /AudioDevice(Create|Start)|AVAudioEngine|AVCaptureSession|AudioQueue|AudioUnit|AudioComponent/
        #expect(library.filter { $0.value.contains(opening) }.keys.sorted() == ["OutputDevices"])
        let file = try #require(library["OutputDevices"])
        // The only thing it sets is which inputs it does not want, and that comes before the start.
        #expect(file.matches(of: /AudioObjectSetPropertyData/).count == 1)
        #expect(file.matches(of: /AudioDeviceStart\(/).count == 1)
        #expect(file.contains(/kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput/))
        let order = /status = Self.switchOffInputs.*\n\s*if status == noErr \{ status = AudioDeviceStart/
        #expect(file.contains(order))
        // Whether another program has the card for itself alone it may only ask.
        #expect(file.matches(of: /HogMode/).count == 1)
        #expect(file.contains(/value\(id, kAudioDevicePropertyHogMode/))
        for word in ["PropertyDefault", "VolumeScalar", "PropertyMute", "BufferFrameSize"] {
            #expect(!file.contains(word), "\(word)")
        }
        for folder in [".", "../TonewireNetTests", "../TonewireCoreTests", "../TonewireTestSupport"] {
            for (name, text) in try code(folder) where name != "AudioDeviceClockTests" {
                let real = /SystemOutputDevices|(AudioDeviceClock|CuePlayer)(\.devices|\(uid: [^,()]*\)|\(\))/
                #expect(!text.contains(real), "\(name)")
            }
        }
    }
}
