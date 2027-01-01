// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import Foundation
import Testing
import TonewireCore
import TonewireNet
@testable import TonewireApp
@testable import TonewireEngine

/// The file for whoever has to find out later what has happened.
@Suite struct DiaryTests {
    @Test("Two files, never larger than they may be, and every line has its time") func files() throws {
        let folder = TestFolder()
        let diary = Diary(folder: folder.url.appending(path: "Logs"), limit: 1000)
        for i in 0..<100 { diary.write("Line \(i)", at: Date(timeIntervalSince1970: Double(i))) }
        diary.finish()
        let all = try FileManager.default.contentsOfDirectory(
            at: diary.file.deletingLastPathComponent(), includingPropertiesForKeys: [.fileSizeKey])
        #expect(all.map(\.lastPathComponent).sorted() == ["Tonewire.log", "Tonewire.old.log"])
        #expect(try all.allSatisfy { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize! <= 1000 })
        let last = try String(contentsOf: diary.file, encoding: .utf8).split(separator: "\n").last
        #expect(last?.hasSuffix("  Line 99") == true && last?.contains(/^\d{4}-\d\d-\d\d \d\d:\d\d:39/) == true)
    }

    @Test("One line for everything that changes, and nothing private in it") func lines() {
        var chronicle = Chronicle()
        var other = Chronicle()
        func sound(_ way: SoundWay?, _ delay: Int64?, _ seconds: Int64) -> [String] {
            var sight = Chronicle.Sight()
            (sight.way, sight.delay) = (way, delay)
            return other.note(sight, at: seconds * FrameTime.second).filter { $0.hasPrefix("Sound from") }
        }
        // The way of the sound at once, and once how long it takes.
        #expect(sound(nil, nil, 0).isEmpty)
        #expect(sound(.shared, 8_049_000, 1) == ["Sound from programs: without the microphone"])
        #expect(sound(.shared, 8_049_000, 10).isEmpty && sound(.shared, nil, 11).isEmpty)
        #expect(sound(.shared, 8_049_000, 12) == ["Sound from programs: 8.0 ms until it leaves, 0 dropouts"])
        #expect(sound(.shared, 9_000_000, 99).isEmpty)
        #expect(sound(.microphone(.refused("it is another app")), nil, 100)
            == ["Sound from programs: through the microphone, because it is another app"])
        let secret = "00-00-5E-FF-FE-00-53-02"
        let clock = PTPClock(announced: "ptp=IEEE1588-2008:\(secret):0")!
        let home = KnownNetwork(id: "abcdef", hasRouter: true, range: "192.0.2.0/24", lastSeen: 1)
        var (sight, all) = (Chronicle.Sight(), [String]())
        func note(_ seconds: Int64 = 0) -> [String] {
            let new = chronicle.note(sight, at: seconds * FrameTime.second)
            all += new
            return new
        }
        (sight.interface, sight.asksFirst, sight.hasCard) = ("en7", true, true)
        #expect(note() == ["Interface: en7", "Asks before it sends in a new network", "Sound card: there"])
        #expect(note().isEmpty)
        (sight.address, sight.place) = (0xC000_0207, .asking(home))
        #expect(note() == [
            "Network: abcd (192.0.2.0/24, with a router), nobody has answered", "Address: 192.0.2.7",
        ])
        var answered = home
        answered.sends = true
        sight.place = .allowed(answered)
        #expect(note().map { $0.hasPrefix("Answer for network abcd") } == [true])
        (sight.clock, sight.isSending, sight.light) = (.following(clock), true, .green)
        #expect(note() == ["Network clock: follows number 1", "Sending: on, in the time of the network"])
        (sight.clock, sight.cannotAnnounce) = (.problem(.portTaken), true)
        #expect(note().count == 2)
        sight.incoming = [0: ("239.69.1.1:5004", .playing)]
        sight.light = .orange(.incoming(name: "Anna", .missing))
        #expect(note().last == "Receiving 1 (239.69.1.1:5004): playing")
        sight.dropouts = 3
        #expect(note(30).isEmpty)
        #expect(note(61) == ["The sound card had no sound ready 3 times in the last minute"])
        #expect(!all.joined().contains("Anna") && !all.joined().uppercased().contains("5E"))
    }
}

/// What is new in the menu of the icon.
@MainActor @Suite struct MenuTests {
    @Test("Ask first, restart, about: in the menu only, and the switch is remembered") func menu() throws {
        let folder = TestFolder()
        let (desk, login, memory) = (PretendedDesk(), PretendedLogin(), PretendedMemory())
        let engine = Engine(store: folder.store, card: PretendedCard(), network: PretendedNetwork(), desk: desk)
        let model = AppModel(
            engine, login: login, memory: memory, desk: desk, diary: Diary(folder: folder.url))
        let (delegate, menu) = (AppDelegate(model, only: nil, showsWindow: false), NSMenu())
        delegate.fill(menu)
        #expect(menu.items.filter { !$0.isSeparatorItem }.dropFirst().map(\.title) == [
            Words.menuShow, .menuAskFirst, .menuRestart, .menuAbout, .menuQuit,
        ].map(\.text))
        let item = try #require(menu.item(withTitle: Words.menuAskFirst.text))
        #expect(item.state == .on && desk.asksFirst)
        desk.move(to: PretendedDesk.new)
        #expect(!desk.maySend)
        model.change(asksFirst: false)
        delegate.fill(menu)
        #expect(!memory.asksFirst && !desk.asksFirst)
        #expect(menu.item(withTitle: Words.menuAskFirst.text)?.state == .off)
        // An open question is gone. Asking again, it is back: nobody has ever answered here.
        if case .allowed = desk.place {} else { Issue.record("It still asks") }
        model.change(asksFirst: true)
        if case .asking = desk.place {} else { Issue.record("It does not ask again") }
        var shown: [URL] = []
        model.reveal = { shown.append($0) }
        model.showDiary()
        #expect(shown.map(\.lastPathComponent) == ["Tonewire.log"])
    }

    @Test("The switch: whatever cannot be read means that it asks") func memory() throws {
        let name = "org.tonewire.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(UserMemory(defaults).asksFirst)
        for wrong in ["no", ["x"], Data([0])] as [Any] {
            defaults.set(wrong, forKey: "asksFirst")
            #expect(UserMemory(defaults).asksFirst)
        }
        UserMemory(defaults).asksFirst = false
        #expect(!UserMemory(defaults).asksFirst)
    }

    @Test("A restart shows the window only if it was open") func window() {
        for (arguments, hadWindow, shows) in [
            ([Launch.again], false, false), ([Launch.again], true, true), ([Launch.byLaunchd], false, false),
            ([], false, true), ([Launch.afterwards], false, true),
        ] { #expect(Launch.showsWindow(arguments, hadWindow: hadWindow) == shows) }
        #expect(Launch.start([Launch.again]) == .afterwards)
    }
}
