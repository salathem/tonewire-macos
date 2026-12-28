// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireEngine

extension Setup {
    /// What most tests use.
    static func test(
        name: String = "Stage", channels: Int = 2, group: String = "239.69.10.1", port: UInt16 = 5004,
        id: UInt64 = 7_000
    ) -> Setup {
        Setup(
            id: id, name: name, channels: channels, interface: "en7", interfaceTitle: "Ethernet",
            firstGroup: address(group), port: port)
    }
}

/// A folder of its own for every test, and nothing is left of it afterwards.
final class TestFolder {
    let url = URL.temporaryDirectory.appending(
        path: "tonewire-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    var store: SetupStore { SetupStore(folder: url) }
    var file: URL { url.appending(path: "setup.json") }
    var previous: URL { url.appending(path: "setup.previous.json") }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
}

@Suite struct SetupTests {
    @Test("What was stored comes back, and a person can read it")
    func comesBack() throws {
        let folder = TestFolder()
        #expect(folder.store.load() == .nothing)
        var setup = Setup.test(name: "Bühne «gross»", channels: 64, id: .max)
        setup.interfaceTitle = ""
        try folder.store.save(setup)
        #expect(folder.store.load() == .found(setup))
        let text = try String(contentsOf: folder.file, encoding: .utf8)
        #expect(text.contains("\"address\" : \"239.69.10.1\"") && text.contains("\"channels\" : 64"))
        // There was nothing to keep, and nothing to change.
        try folder.store.save(setup)
        #expect(!FileManager.default.fileExists(atPath: folder.previous.path()))
    }

    @Test("What cannot be read means: set it up again. A copy of it stays", arguments: [
        "", "{", "null", "[]", "{}", "\u{0}\u{1}", #"{"format":1}"#, #"{"format":2}"#,
    ])
    func unreadable(_ text: String) throws {
        let folder = TestFolder()
        try folder.write(text)
        #expect(folder.store.load() == .unreadable)
        try folder.store.save(.test())
        #expect(folder.store.load() == .found(.test()))
        #expect(try Data(contentsOf: folder.previous) == Data(text.utf8))
    }

    @Test(
        "One wrong value makes all of it invalid",
        arguments: [
            ("\"channels\" : 2", "\"channels\" : 3"), ("\"channels\" : 2", "\"channels\" : -2"),
            ("\"channels\" : 2", "\"channels\" : \"2\""), ("\"format\" : 1", "\"format\" : 9"),
            ("239.69.10.1", "224.0.0.1"), ("239.69.10.1", "192.0.2.1"), ("239.69.10.1", "239.69.10"),
            ("239.69.10.1", "239.255.10.1"), ("239.69.10.1", "239.69.10.255"),
            ("\"port\" : 5004", "\"port\" : 80"),
            ("\"port\" : 5004", "\"port\" : 9875"), ("\"port\" : 5004", "\"port\" : 70000"), ("Stage", "  "),
            ("Stage", String(repeating: "x", count: 65)), ("Stage", "A\\nB"), ("en7", ""),
            ("\"id\"", "\"it\""),
        ])
    func oneWrongValue(_ change: (from: String, to: String)) throws {
        let folder = TestFolder()
        try folder.store.save(.test())
        let text = try String(contentsOf: folder.file, encoding: .utf8)
        try #require(text.contains(change.from))
        try folder.write(text.with(change.from, change.to))
        #expect(folder.store.load() == .unreadable)
    }

    @Test func nonsenseNeverCrashes() throws {
        let folder = TestFolder()
        try folder.store.save(.test())
        let good = Array(try Data(contentsOf: folder.file))
        var random = SeededRandom(1)
        for _ in 0..<500 {
            var bytes = good
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                bytes[Int.random(in: bytes.indices, using: &random)] = .random(in: 0 ... .max, using: &random)
            }
            if Bool.random(using: &random) { bytes.removeLast(.random(in: 0...bytes.count, using: &random)) }
            try Data(bytes).write(to: folder.file)
            if case .found(let setup) = folder.store.load() { #expect(setup.problem == nil) }
        }
    }

    @Test("Every change keeps the one before")
    func keepsThePrevious() throws {
        let folder = TestFolder()
        for channels in [2, 4, 8] { try folder.store.save(.test(channels: channels)) }
        #expect(
            try JSONDecoder().decode(Setup.self, from: Data(contentsOf: folder.previous))
                == .test(channels: 4))
    }

    @Test func cannotBeStored() throws {
        let folder = TestFolder()
        try folder.write("")
        // Here a file is where the folder should be.
        #expect(throws: SetupStore.Failure.self) { try SetupStore(folder: folder.file).save(.test()) }
    }

    @Test func rememberedVersion() throws {
        let folder = TestFolder()
        #expect(folder.store.lastVersion == 0)
        try folder.store.save(.test())
        folder.store.lastVersion = 4_000_000_001
        #expect(folder.store.lastVersion == 4_000_000_001)
        try Data("nonsense".utf8).write(to: folder.url.appending(path: "announced"))
        #expect(folder.store.lastVersion == 0)
    }

    @Test("A rolled address has room for eight streams, and is always one that may be used")
    func rolledAddress() {
        var random = SeededRandom(2)
        var seen: Set<UInt32> = []
        for _ in 0..<20_000 {
            let group = Setup.randomGroup(using: &random)
            seen.insert(group)
            var setup = Setup.test(channels: 64)
            setup.firstGroup = group
            #expect(setup.problem == nil && setup.hasUsualAddress)
        }
        // Two computers hardly ever get the same one.
        #expect(seen.count > 16_000)
        var other = Setup.test(group: "239.1.2.3")
        #expect(other.problem == nil && !other.hasUsualAddress)
        other.firstGroup = address("239.69.10.250")
        #expect(other.problem == nil)
        // The sixth stream would end in 255.
        other.channels = 64
        #expect(other.problem == .address)
    }

    @Test(
        "Eight channels each, one address after the other, and every stream with its own numbers",
        arguments: [
            (2, [2]), (4, [4]), (8, [8]), (16, [8, 8]), (32, [8, 8, 8, 8]),
            (64, Array(repeating: 8, count: 8)),
        ])
    func streams(_ size: (channels: Int, each: [Int])) throws {
        let setup = Setup.test(channels: size.channels)
        let streams = setup.streams(lastVersion: 5)
        #expect(
            streams.map(\.channels) == size.each
                && streams.allSatisfy { $0.format == .l24 && $0.lastVersion == 5 })
        #expect(
            streams.compactMap(\.target?.group)
                == size.each.indices.map { address("239.69.10.1") + UInt32($0) })
        #expect(Set(streams.map { OwnAnnouncement.session(for: $0.id) }).count == streams.count)
        #expect(Set(streams.map { OwnAnnouncement.ssrcBase(for: $0.id) }).count == streams.count)
        if size.channels == 8 { #expect(streams.map(\.name) == ["Stage"]) }
        if size.channels == 16 { #expect(streams.map(\.name) == ["Stage 1–8", "Stage 9–16"]) }
        // More channels change nothing about the first stream but its name.
        #expect(streams[0].id == 7_000)
    }
}

/// The answers for every network. Without them nothing goes out anywhere.
@Suite struct NetworkStoreTests {
    private let all = [
        KnownNetwork(
            id: "a", hasRouter: true, range: "192.0.2.0/24", lastSeen: 1_798_761_600, sends: true,
            givesClock: true),
        KnownNetwork(
            id: "b", hasRouter: false, range: "203.0.113.128/25", lastSeen: 1_798_761_601, sends: false),
        KnownNetwork(id: "c", hasRouter: true, range: "", lastSeen: 0, givesClock: true),
    ]
    private let folder = TestFolder()
    private var file: URL { folder.url.appending(path: "networks.json") }

    @Test("What was stored comes back, and a person can read where that was and when") func comesBack() throws
    {
        #expect(folder.store.loadNetworks().isEmpty)
        try folder.store.save(all)
        #expect(folder.store.loadNetworks() == all)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("192.0.2.0\\/24") || text.contains("192.0.2.0/24"))
        #expect(text.contains("\"lastSeen\" : \"2027-01-01T00:00:00Z\""))
        try folder.store.save([])
        #expect(folder.store.loadNetworks().isEmpty)
    }

    @Test("Nobody can read it: nothing is allowed anywhere, and it asks again", arguments: [
        "", "[", "{}", "[{\"id\": 7}]", "[{\"id\": \"a\", \"sends\": true}]",
    ])
    func unreadable(_ text: String) throws {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        #expect(folder.store.loadNetworks(clocks: ["x"]).isEmpty)
    }

    @Test("From an older version: the setup stays, the clock too, but nobody has allowed any sound yet")
    func older() throws {
        // As 0.1.0, 0.2.0 and 0.3.0 have written it. None of them knew anything about networks.
        try folder.store.save(Setup.test())
        let known = folder.store.loadNetworks(clocks: ["y", "x"])
        #expect(known.map(\.id) == ["x", "y"] && known.allSatisfy { $0.givesClock && $0.sends == nil })
        #expect(folder.store.load() == .found(.test()))
        // Only once. After that the file counts, whatever is in it.
        try folder.store.save([all[1]])
        #expect(folder.store.loadNetworks(clocks: ["y", "x"]) == [all[1]])
    }
}
