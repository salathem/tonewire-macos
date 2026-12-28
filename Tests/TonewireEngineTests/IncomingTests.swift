// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// What a device announces.
func found(
    _ name: String = "Mix", _ group: String = "239.69.40.1", port: UInt16 = 5004, channels: Int = 2,
    rate: Int = 48_000, format: SampleFormat = .l24, payloadType: UInt8 = 98, formats: Int = 1,
    source: String = "192.0.2.50", seenRecently: Bool = true, session: UInt64? = nil, origin: String? = nil,
    clock: String? = nil, heard: Int64 = 0
) -> AnnouncementList.Entry {
    AnnouncementList.Entry(
        stream: Announcement.Stream(
            name: name, group: group, port: port, channels: channels, rate: rate, format: format,
            payloadType: payloadType, offeredFormats: formats, clock: clock),
        source: address(source), seenRecently: seenRecently,
        identity: session.map { Announcement.Identity(session: $0, origin: origin ?? source) }, heard: heard)
}

@Suite struct IncomingTests {
    /// Streams with so many channels, one after the other.
    private func incoming(_ channels: Int..., on card: Int = 64) throws -> Incoming {
        var incoming = Incoming()
        for (i, count) in channels.enumerated() {
            let entry = found("S\(i)", "239.69.40.\(i + 1)", channels: count, session: UInt64(i) + 70)
            try incoming.add(entry, .test(channels: card))
        }
        return incoming
    }

    @Test("Each one takes the next free inputs, and keeps them when another one goes")
    func inputs() throws {
        var it = try incoming(2, 2, 8, 1)
        #expect(it.streams.map(\.inputs) == [1...2, 3...4, 5...12, 13...13])
        it.remove(1)
        #expect(it.streams.map(\.inputs) == [1...2, 5...12, 13...13] && it.streams.map(\.slot) == [0, 2, 3])
        // Three do not fit into the gap, two do.
        try it.add(found("Three", "239.69.41.1", channels: 3), .test(channels: 64))
        try it.add(found("Two", "239.69.41.2"), .test(channels: 64))
        #expect(it.streams.map(\.name) == ["S0", "Two", "S2", "S3", "Three"])
        #expect(it.streams.map(\.inputs) == [1...2, 3...4, 5...12, 13...13, 14...16])
        #expect(Set(it.streams.map(\.slot)).count == 5)
        it.remove(0)
        it.remove(9)
        #expect(it.streams.first?.inputs == 3...4 && it.streams.count == 4)
        // A smaller card has only some of them.
        #expect(it.streams.map { $0.room(on: 6) } == [2, 2, 0, 0])
    }

    @Test("What cannot be taken, and why")
    func refusals() throws {
        let setup = Setup.test(channels: 4)
        var it = Incoming()
        func refusal(_ entry: AnnouncementList.Entry, _ setup: Setup = setup) -> Incoming.Refusal? {
            var copy = it
            do throws(Incoming.Refusal) { try copy.add(entry, setup) } catch { return error }
            return nil
        }
        #expect(refusal(found(rate: 96_000)) == .rate(96_000))
        #expect(refusal(found(format: .other("AM824"))) == .format("AM824"))
        #expect(refusal(found(channels: 9)) == .channels(9))
        #expect(refusal(found(channels: 5)) == .noInputs(free: 4))
        #expect(refusal(found(format: .l16)) == nil && refusal(found("", "224.0.0.9", channels: 1)) == nil)
        for wrong in ["192.0.2.1", "239.255.255.255", "", "x"] {
            #expect(refusal(found("", wrong)) == .address)
        }
        #expect(refusal(found(port: 0)) == .address)
        // Our own ones, but only as long as they go out.
        #expect(refusal(found("", "239.69.10.1")) == .own)
        #expect(
            refusal(found("", "239.69.10.1", port: 5006)) == nil && refusal(found("", "239.69.10.2")) == nil)
        var listener = setup
        listener.sends = false
        #expect(refusal(found("", "239.69.10.1"), listener) == nil)

        try it.add(found(), setup)
        #expect(refusal(found("Other name")) == .alreadyThere && refusal(found(port: 5006)) == nil)
        try it.add("", group: "239.69.42.1", port: 5004, format: .l16, channels: 1, setup)
        #expect(it.streams.last?.name == "239.69.42.1" && it.streams.last?.announced == nil)
        #expect(refusal(found("", "239.69.43.1")) == .noInputs(free: 1))
        #expect(throws: Incoming.Refusal.address) {
            try it.add("", group: "239.69", port: 5004, format: .l24, channels: 1, setup)
        }
        it = try incoming(1, 1, 1, 1, 1, 1, 1, 1)
        #expect(refusal(found("", "239.69.43.1"), .test(channels: 64)) == .tooMany)
        it = try incoming(4, on: 4)
        #expect(refusal(found("", "239.69.43.1")) == .noInputs(free: 0))
    }

    @Test(
        "The list to choose from: without our own streams, and with the reason beside each that does not work"
    )
    func choices() throws {
        let setup = Setup.test(channels: 16)
        var it = Incoming()
        try it.add(found(), setup)
        let all = [
            found(), found("Own", "239.69.10.2"), found("Next", "239.69.40.2", channels: 8),
            found("Fast", "239.69.40.3", rate: 96_000), found("Old", "239.69.40.4", seenRecently: false),
        ]
        let choices = it.choices(in: all, setup)
        #expect(choices.map(\.entry.stream.name) == ["Mix", "Next", "Fast", "Old"])
        #expect(choices.map(\.state) == [.taken(1...2), .free(3...10), .refused(.rate(96_000)), .free(3...4)])
        #expect(Set(choices.map(\.id)).count == 4)
    }

    @Test("What a listener gets is what was announced, also after a restart without any announcement")
    func wanted() throws {
        let setup = Setup.test()
        let all = [
            found(), found(clock: "ptp=IEEE1588-2008:00-00-5E-FF-FE-00-53-01:0"),
            found(format: .l16, payloadType: 96, formats: 2),
            found(session: .max, origin: "192.0.2.51"),
            found(session: 0, origin: ""),
        ]
        for entry in all {
            var it = Incoming()
            try it.add(entry, setup)
            it.change(delay: 200, of: 0)
            let folder = TestFolder()
            try folder.store.save(it)
            #expect(
                folder.store.loadIncoming() == .found(it)
                    && it.streams[0].wanted == WantedStream(slot: 0, entry))
            #expect(it.streams[0].announced?.identity == entry.identity && it.streams[0].delay == 200)
        }
        var it = Incoming()
        try it.add("Hand", group: "239.69.42.1", port: 5006, format: .l16, channels: 2, setup)
        let expected = try #require(ExpectedStream(format: .l16, channels: 2))
        #expect(
            it.streams[0].wanted
                == WantedStream(slot: 0, group: "239.69.42.1", port: 5006, expected: expected))
    }

    @Test("Only the one that nobody has changed or removed since then is replaced")
    func replaces() throws {
        var it = try incoming(2, 2)
        let old = it.streams[0]
        var new = old
        new.name = "New"
        it.change(delay: 30, of: 0)
        it.replace(old, with: new)
        #expect(it.streams[0].name == "S0" && it.streams[0].delay == 30)
        it.change(delay: nil, of: 0)
        it.replace(old, with: new)
        #expect(it.streams[0].name == "New" && it.streams[1].name == "S1")
        for (wish, delay) in [(0, 3), (500, 500), (9000, 500)] {
            it.change(delay: wish, of: 1)
            #expect(it.streams[1].delay == delay)
        }
    }

    @Test("Its device sends other channels: it keeps its first input if there is room, and nobody else moves")
    func adapts() throws {
        func inputs(_ it: Incoming, _ i: Int, _ channels: Int, on card: Int = 16) -> ClosedRange<Int>? {
            let entry = found("S", "239.69.40.\(i + 1)", channels: channels, session: 70)
            guard let new = try? it.adapted(it.streams[i], to: entry, on: card) else { return nil }
            #expect(new.channels == channels && new.slot == it.streams[i].slot && new.name == "S")
            var copy = it
            copy.replace(it.streams[i], with: new)
            #expect(
                copy.streams.first { $0.slot == new.slot } == new && copy.streams.count == it.streams.count)
            for old in it.streams where old.slot != new.slot { #expect(copy.streams.contains(old)) }
            return new.inputs
        }
        var it = try incoming(2, 2, 2)
        it.change(delay: 30, of: 0)
        #expect(inputs(it, 0, 1) == 1...1 && inputs(it, 0, 2) == 1...2 && inputs(it, 0, 3) == 7...9)
        #expect(
            inputs(it, 1, 8) == 7...14 && inputs(it, 2, 8) == 5...12 && inputs(it, 2, 8, on: 12) == 5...12)
        #expect(inputs(it, 2, 8, on: 11) == nil && inputs(it, 0, 8, on: 13) == nil)
        let eight = found("S", "239.69.40.1", channels: 8, session: 70)
        #expect(try it.adapted(it.streams[0], to: eight, on: 16).delay == 30)
        #expect(throws: Incoming.Refusal.noInputs(free: 7)) {
            try it.adapted(it.streams[0], to: eight, on: 13)
        }
        #expect(throws: Incoming.Refusal.rate(96_000)) {
            try it.adapted(it.streams[0], to: found(rate: 96_000), on: 16)
        }
        #expect(throws: Incoming.Refusal.channels(9)) {
            try it.adapted(it.streams[0], to: found(channels: 9), on: 16)
        }
        // The next free ones may also be in front of it, and its own ones are free too.
        it.remove(0)
        #expect(inputs(it, 0, 4) == 1...4 && inputs(it, 0, 5) == 7...11 && inputs(it, 0, 2) == 3...4)
        // Somebody has taken its place in the meantime.
        let new = try it.adapted(it.streams[1], to: found("S", "239.69.40.3", channels: 4), on: 16)
        let old = it.streams[1]
        try it.add(found("Quick", "239.69.77.1", channels: 8), .test(channels: 16))
        let before = it
        it.replace(old, with: new)
        #expect(it == before && it.streams.map(\.inputs) == [3...4, 5...6, 7...14])
    }

    // MARK: - The files

    @Test("The setup of version 0.1 is used without a question, and nothing in its file changes")
    func versionOne() throws {
        // Exactly as version 0.1.0 has written it.
        let file = """
            {
              "address" : "239.69.31.90",
              "channels" : 8,
              "format" : 1,
              "id" : 11529215046068469760,
              "interface" : "en0",
              "interfaceTitle" : "Ethernet",
              "name" : "Bühne",
              "port" : 5004
            }
            """
        let folder = TestFolder()
        try folder.write(file)
        guard case .found(let setup) = folder.store.load() else {
            Issue.record("It cannot be read")
            return
        }
        #expect(setup.sends && setup.name == "Bühne" && setup.channels == 8 && setup.sendDelay == 10)
        #expect(setup.id == 11_529_215_046_068_469_760 && setup.receiveDelay == 10)
        #expect(folder.store.loadIncoming() == .nothing)
        try folder.store.save(setup)
        #expect(try String(contentsOf: folder.file, encoding: .utf8) == file)
        #expect(!FileManager.default.fileExists(atPath: folder.previous.path()))

        // Version 0.1.0 needs these, and takes no notice of anything else.
        var new = setup
        (new.sends, new.channels, new.sendDelay, new.receiveDelay) = (false, 64, 5, 200)
        try folder.store.save(new)
        #expect(folder.store.load() == .found(new))
        let written = try #require(
            try JSONSerialization.jsonObject(with: Data(contentsOf: folder.file)) as? [String: Any])
        #expect(written["format"] as? Int == 1 && written["sends"] as? Bool == false)
        #expect(Set(written.keys).isSuperset(of: ["id", "name", "channels", "interface", "address", "port"]))
        // The streams have a file of their own. So version 0.1.0 cannot lose them.
        try folder.store.save(try incoming(2))
        #expect(folder.store.load() == .found(new))
    }

    @Test("Our own streams keep their numbers, whatever address they go to")
    func ownNumbers() {
        var setup = Setup.test(channels: 64)
        let before = setup.streams(lastVersion: 0).map(\.id)
        (setup.firstGroup, setup.port, setup.name) = (address("239.69.77.1"), 6000, "Other")
        #expect(setup.streams(lastVersion: 0).map(\.id) == before)
    }

    @Test func delaysStayInRange() {
        var setup = Setup.test()
        for (wish, sending, receiving) in [
            (0, 3, 3), (3, 3, 3), (100, 100, 100), (200, 100, 200), (1000, 100, 500),
        ] {
            (setup.sendDelay, setup.receiveDelay) = (wish, wish)
            #expect(setup.sendDelay == sending && setup.receiveDelay == receiving)
            #expect(setup.isSameWork(as: .test()))
        }
        // The blocks of the card are as large as these delays allow.
        for (sending, receiving, frames) in [
            (10, [10], 128), (3, [10], 32), (4, [10], 64), (10, [3], 32), (10, [5], 64), (50, [50], 256),
            (100, [500, 4], 32), (100, [9], 64), (100, [19], 128), (100, [20], 256),
        ] {
            #expect(
                SoundDelay.cardFrames(sending: sending, receiving: receiving) == frames,
                "\(sending) \(receiving)")
        }
    }

    @Test(
        "One wrong value makes the whole list invalid. A copy of it stays",
        arguments: [
            ("\"format\" : 1", "\"format\" : 2"), ("\"slot\" : 1", "\"slot\" : 0"),
            ("\"slot\" : 1", "\"slot\" : 8"),
            ("\"firstInput\" : 3", "\"firstInput\" : 2"), ("\"firstInput\" : 3", "\"firstInput\" : 64"),
            ("\"firstInput\" : 1", "\"firstInput\" : 0"), ("\"channels\" : 2", "\"channels\" : 9"),
            ("\"channels\" : 2", "\"channels\" : 9223372036854775807"), ("L24", "L20"),
            ("239.69.40.2", "239.69.40.1"), ("239.69.40.2", "192.0.2.1"), ("239.69.40.2", "239.255.255.255"),
            ("\"source\" : \"192.0.2.50\"", "\"source\" : \"x\""), ("\"port\" : 5004", "\"port\" : 0"),
            ("\"streams\"", "\"strings\""), ("\"session\" : 70", "\"session\" : -1"),
        ])
    func oneWrongValue(_ change: (from: String, to: String)) throws {
        let folder = TestFolder()
        let good = try incoming(2, 2)
        try folder.store.save(good)
        let file = folder.url.appending(path: "received.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        try #require(text.contains(change.from), "\(text)")
        let wrong = text.with(change.from, change.to)
        try Data(wrong.utf8).write(to: file)
        #expect(folder.store.loadIncoming() == .unreadable)
        try folder.store.save(good)
        #expect(folder.store.loadIncoming() == .found(good))
        let copy = folder.url.appending(path: "received.previous.json")
        #expect(try String(contentsOf: copy, encoding: .utf8) == wrong)
    }

    @Test func nonsenseNeverCrashes() throws {
        let folder = TestFolder()
        try folder.store.save(try incoming(2, 8, 1))
        let file = folder.url.appending(path: "received.json")
        let good = Array(try Data(contentsOf: file))
        var random = SeededRandom(5)
        for _ in 0..<1000 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                bytes[Int.random(in: bytes.indices, using: &random)] = .random(in: 32...126, using: &random)
            }
            try Data(bytes).write(to: file)
            guard case .found(let it) = folder.store.loadIncoming() else { continue }
            #expect(it.streams.allSatisfy { $0.wanted != nil && $0.inputs.upperBound <= 64 })
        }
    }
}

/// When a stream is followed to another address, and when not. In artificial time.
@Suite struct TrackerTests {
    /// A stream that has played for a while, and what is announced.
    private struct Scene {
        var tracker = StreamTracker()
        var stream: IncomingStream
        var found: [AnnouncementList.Entry]
        var now: Int64 = 1000 * FrameTime.second

        init(
            _ entry: AnnouncementList.Entry, beside others: [AnnouncementList.Entry] = [],
            plays seconds: Int = 61
        ) {
            var incoming = Incoming()
            try? incoming.add(entry, .test())
            stream = incoming.streams[0]
            found = [entry] + others
            for _ in 0...seconds {
                #expect(look(plays: true) == nil)
                later(1, [entry] + others)
            }
            now -= FrameTime.second
        }

        /// `size`: packets arrive that do not fit, with so many bytes per frame, and for so many seconds.
        mutating func look(
            arrives: Bool? = nil, plays: Bool = false, taken: String = "", size: Int? = nil,
            wrongFor: Double = 9
        ) -> StreamTracker.Finding? {
            tracker.note(found)
            let arrival = StreamTracker.Arrival(
                arrives: arrives ?? (plays || size != nil), plays: plays, bytesPerFrame: size,
                wrongFor: size == nil ? 0 : Int64(wrongFor * 1e9))
            return tracker.look(stream, arrival, in: found, at: now) { group, _ in group == IPv4.number(taken)
            }
        }

        /// So many seconds later, and from now on this is announced.
        mutating func later(_ seconds: Double, _ entries: [AnnouncementList.Entry]) {
            now += Int64(seconds * 1e9)
            found = entries.map { entry in
                AnnouncementList.Entry(
                    stream: entry.stream, source: entry.source, seenRecently: true, identity: entry.identity,
                    heard: now)
            }
        }
        mutating func later(_ seconds: Double, _ entries: AnnouncementList.Entry...) {
            later(seconds, entries)
        }

        /// Where it goes. `nil`: it stays.
        mutating func target() -> String? {
            guard case .follow(let entry) = look() else { return nil }
            return entry.stream.group
        }
    }

    private let here = found("Mix", "239.69.40.1", session: 7)
    private let there = found("Mix", "239.69.99.9", port: 6004, payloadType: 97, session: 7)
    private let newOrigin = found("Mix", "239.69.99.9", source: "192.0.2.77", session: 7)
    private let newName = found("New", "239.69.99.9", session: 7)

    @Test("The source begins again at another address. Five seconds after the last packet it is followed")
    func follows() throws {
        var scene = Scene(here, plays: 0)
        scene.later(1, there)
        #expect(scene.look() == nil)
        scene.later(3.9, there)
        #expect(scene.look() == nil)
        scene.later(0.2, there)
        #expect(scene.look() == .follow(scene.found[0]))
        // The same number, origin and name: also after hours, and if it was there before.
        for beside in [[], [there]] {
            scene = Scene(here, beside: beside, plays: 0)
            scene.later(20_000, there)
            #expect(scene.target() == "239.69.99.9")
        }
    }

    @Test(
        "As long as packets come, nobody can lead it away, not even if they are wrong"
    )
    func isNotLedAway() {
        var scene = Scene(here)
        for _ in 0..<20 {
            scene.later(1, there)
            #expect(scene.look(plays: true) == nil)
        }
        for _ in 0..<20 {
            scene.later(1, there)
            #expect(scene.look(arrives: true) == nil)
        }
        // Announced while packets still came, and never again since then.
        scene.now += 20 * FrameTime.second
        #expect(scene.look() == nil)
    }

    @Test(
        "Its device still says that it is here, or it is at several places at once, or somebody else is there"
    )
    func staysWhenUnclear() {
        for other in [there, newOrigin, newName] {
            var scene = Scene(here)
            scene.later(6, here, other)
            #expect(scene.look() == nil)
            // The same one once more.
            let copy = found(
                other.stream.name, "239.69.99.8", session: 7, origin: other.identity?.origin)
            scene.later(1, other, copy)
            #expect(scene.look() == nil)
            scene.later(1, other)
            #expect(scene.look(taken: "239.69.99.9") == nil && scene.target() == "239.69.99.9")
        }
    }

    @Test("Another sound at another address: only if the number, the origin and the name are all the same")
    func anotherSoundElsewhere() {
        for (channels, format) in [(8, SampleFormat.l24), (2, .l16), (1, .l24)] {
            var scene = Scene(here)
            scene.later(6, found("Mix", "239.69.99.9", channels: channels, format: format, session: 7))
            #expect(scene.target() == "239.69.99.9")
            for (name, source) in [("New", "192.0.2.50"), ("Mix", "192.0.2.77")] {
                scene = Scene(here)
                scene.later(
                    6,
                    found(name, "239.69.99.9", channels: channels, format: format, source: source, session: 7)
                )
                #expect(scene.look() == nil)
            }
        }
    }

    @Test("Another sound at the same address: after two seconds, and only if the size of the packets fits it")
    func anotherSoundHere() {
        for (channels, format, size) in [(8, SampleFormat.l24, 24), (2, .l16, 4), (1, .l24, 3), (3, .l16, 6)]
        {
            let new = found("Mix", "239.69.40.1", channels: channels, format: format, session: 7)
            var scene = Scene(here, plays: 0)
            scene.later(1, new)
            // It still plays, or nothing comes at all.
            #expect(scene.look(plays: true) == nil && scene.look() == nil)
            #expect(scene.look(size: size, wrongFor: 1.9) == nil)
            #expect(scene.look(size: size, wrongFor: 2) == .follow(scene.found[0]))
            // The packets say something else.
            for wrong in [size + 1, size * 2, 1] { #expect(scene.look(size: wrong) == nil) }
            // It is announced by another device.
            for (name, source, session) in [
                ("New", "192.0.2.77", UInt64(7)), ("Mix", "192.0.2.50", 9), ("Mix", "192.0.2.77", 8),
            ] {
                scene.later(
                    1,
                    found(
                        name, "239.69.40.1", channels: channels, format: format, source: source,
                        session: session))
                #expect(scene.look(size: size) == nil)
            }
            // The same device with another name, or with another address of its own.
            for (name, source) in [("New", "192.0.2.50"), ("Mix", "192.0.2.77")] {
                scene.later(1, found(
                    name, "239.69.40.1", channels: channels, format: format, source: source, session: 7))
                #expect(scene.look(size: size) == .follow(scene.found[0]))
            }
        }
        // Nobody knows how large these are.
        var scene = Scene(here)
        scene.later(1, found("Mix", "239.69.40.1", format: .other("AM824"), session: 7))
        #expect(scene.look(size: 8) == nil)
    }

    @Test(
        "Only a new name or only a new origin: it must have played for a minute before",
        arguments: [0, 58, 60, 100])
    func similarAfterAMinute(seconds: Int) {
        for other in [newOrigin, newName] {
            var scene = Scene(here, plays: seconds)
            scene.later(6, other)
            #expect(scene.target() == (seconds >= 60 ? "239.69.99.9" : nil), "\(seconds)")
        }
    }

    @Test("Only a new name or only a new origin: it must have come just when this one went away")
    func similarInTime() {
        for other in [newOrigin, newName] {
            for (after, isFollowed) in [(6.0, true), (299, true), (301, false), (4000, false)] {
                var scene = Scene(here)
                scene.later(after, other)
                #expect(scene.target() == (isFollowed ? "239.69.99.9" : nil), "\(after)")
            }
            // Before the last packet, and then once more.
            for (before, isFollowed) in [(4.0, true), (6, false), (50, false)] {
                var scene = Scene(here)
                scene.later(1, here, other)
                #expect(scene.look(plays: true) == nil)
                scene.later(before, here)
                #expect(scene.look(plays: true) == nil)
                scene.later(6, other)
                #expect(scene.target() == (isFollowed ? "239.69.99.9" : nil), "\(before)")
            }
        }
    }

    @Test("A new name and a new origin together: that is another device")
    func bothNew() {
        var scene = Scene(here)
        scene.later(6, found("New", "239.69.99.9", source: "192.0.2.77", session: 7))
        #expect(scene.look() == nil)
    }

    @Test(
        "A device numbers all its streams the same, or two devices are twins: nobody is taken for the other")
    func twins() {
        let sibling = found("Mix 2", "239.69.40.2", session: 7)
        let twin = found("Mix", "239.69.40.3", source: "192.0.2.51", session: 7)
        let namesake = found("Mix", "239.69.40.4", session: 8)
        var scene = Scene(here, beside: [sibling, twin, namesake])
        scene.later(6, sibling, twin, namesake)
        #expect(scene.look() == nil)
        // Its own device comes back, with another address of its own too.
        scene.later(1, sibling, twin, namesake, newOrigin)
        #expect(scene.target() == "239.69.99.9")

        // After a restart of the app nobody knows who was there before.
        scene = Scene(here, beside: [sibling, twin])
        scene.tracker = StreamTracker()
        scene.later(1, sibling, twin)
        #expect(scene.look() == nil)
        scene.later(6, sibling, twin)
        #expect(scene.look() == nil)
        scene.later(1, sibling, twin, there)
        #expect(scene.target() == "239.69.99.9")
    }

    @Test("A new name follows at once, also while it plays. Whoever has another number gives it no name")
    func newNameHere() {
        var scene = Scene(here)
        scene.later(1, found("New", "239.69.40.1", session: 7))
        guard case .rename(let new) = scene.look(plays: true) else {
            Issue.record("It has no new name")
            return
        }
        #expect(new.name == "New" && new.group == scene.stream.group && new.wanted?.port == 5004)
        scene.later(1, found("New", "239.69.40.1", session: 9))
        #expect(scene.look(plays: true) == nil)
    }

    @Test(
        "The device has another address, and sends to the same place: it plays on, and that is noted"
    )
    func newSender() throws {
        var scene = Scene(here)
        let moved = found("Mix", "239.69.40.1", source: "192.0.2.77", session: 7)
        for _ in 0..<60 {
            scene.later(1, moved)
            #expect(scene.look(plays: true) == nil)
        }
        scene.later(1, moved)
        guard case .rename(let new) = scene.look(plays: true) else {
            Issue.record("It was not noted")
            return
        }
        // Nothing begins anew for that.
        #expect(new.wanted == scene.stream.wanted && new.announced?.identity?.origin == "192.0.2.77")
        scene.stream = new
        scene.later(1, moved)
        #expect(scene.look(plays: true) == nil)
        // Two devices say that they are here, in turn: that is never noted.
        for i in 0..<300 {
            scene.later(1, i / 30 % 2 == 0 ? here : moved)
            #expect(scene.look(plays: true) == nil)
        }
        // Its packets were refused, because they are marked in another way than announced. Now that is clear.
        scene.later(1, moved)
        #expect(scene.look(arrives: true) == .follow(scene.found[0]))
    }

    @Test(
        "The same sound at the same address, only marked in another way: followed as soon as it is wrong"
    )
    func newPayloadType() {
        var scene = Scene(here)
        let marked = found("Mix", "239.69.40.1", payloadType: 97, session: 7)
        scene.later(1, marked)
        #expect(scene.look(plays: true) == nil)
        scene.later(1, marked)
        #expect(scene.look(arrives: true) == .follow(scene.found[0]))
        // With other channels it is another sound.
        scene.later(1, found("Mix", "239.69.40.1", channels: 4, session: 7))
        #expect(scene.look(arrives: true) == nil)
    }

    @Test("Entered by hand, or without a number: nobody follows it anywhere")
    func withoutNumber() throws {
        var scene = Scene(found("Mix", "239.69.40.1"))
        scene.later(6, found("Mix", "239.69.99.9"))
        #expect(scene.look() == nil)
        var incoming = Incoming()
        try incoming.add("Mix", group: "239.69.40.1", port: 5004, format: .l24, channels: 2, .test())
        scene = Scene(here)
        scene.stream = incoming.streams[0]
        scene.later(6, there)
        #expect(scene.look() == nil)
    }

    @Test("Whoever floods the network with announcements does not fill the memory") func flood() {
        var tracker = StreamTracker()
        for i in 0..<30_000 {
            tracker.note([found("Mix", "239.\(i / 65_536 + 1).\(i / 256 % 256).\(i % 256)", heard: Int64(i))])
        }
        #expect(tracker.known <= 2001)
    }
}
