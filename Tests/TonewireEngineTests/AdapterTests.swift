// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Synchronization
import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireApp
@testable import TonewireEngine
@testable import struct TonewireNet.LeftPlace

/// Adapters that do not exist.
private final class Sockets: Sendable {
    private let all: Mutex<[WiredInterface]>
    private let count = Atomic<UInt32>(1)
    private let questions = Atomic(0)
    init(_ all: WiredInterface...) { self.all = Mutex(all) }

    func plug(_ new: WiredInterface...) {
        count.add(1, ordering: .relaxed)
        all.withLock { $0 = new }
    }
    var asked: Int { questions.load(ordering: .relaxed) }
    var place: AdapterSearch.Place {
        AdapterSearch.Place(
            all: { [self] in
                questions.add(1, ordering: .relaxed)
                return all.withLock(\.self)
            },
            number: { [self] name in
                all.withLock { $0.contains { $0.id == name } } ? count.load(ordering: .relaxed) : 0
            })
    }
}

private func adapter(_ id: String, _ hardware: String?, on: Bool = true, title: String = "USB LAN")
    -> WiredInterface
{ WiredInterface(id: id, title: title, isConnected: on, hardware: hardware) }

/// The adapter that somebody has chosen, whatever the system calls it.
@Suite struct AdapterTests {
    private func setup(_ hardware: String?) -> Setup {
        var setup = Setup.test()
        (setup.interface, setup.interfaceTitle, setup.interfaceHardware) = ("en8", "USB LAN", hardware)
        return setup
    }

    @Test("It is known by its hardware. Another one is suggested at most, and never taken") func finds() {
        let (ours, other) = (adapter("en8", "a"), adapter("en5", "b"))
        func find(_ hardware: String?, _ all: [WiredInterface]) -> AdapterSearch.Finding {
            AdapterSearch.find(setup(hardware), in: all)
        }
        func missing(_ finding: AdapterSearch.Finding) -> MissingAdapter? {
            if case .missing(let missing) = finding { missing } else { nil }
        }
        #expect(find("a", [other, ours]) == .fine)
        // From before version 0.4.0. Then the name has to be enough, and it learns the rest.
        #expect(find(nil, [other, ours]) == .learned(hardware: "a"))
        #expect(find(nil, [adapter("en8", nil)]) == .fine && find("a", [adapter("en8", nil)]) == .fine)
        // Plugged in elsewhere.
        #expect(find("a", [other, adapter("en11", "a", on: false)]) == .moved(adapter("en11", "a", on: false)))
        // Also if another one has got its name.
        #expect(find("a", [adapter("en8", "b"), adapter("en11", "a")]) == .moved(adapter("en11", "a")))
        // Gone. Only one with a cable is worth a suggestion, and only if it is the only one.
        #expect(missing(find("a", [other]))?.suggestion == other)
        #expect(missing(find("a", [other, adapter("en4", "c", on: false)]))?.suggestion == other)
        #expect(missing(find("a", [other, adapter("en4", "c")]))?.suggestion == nil)
        #expect(missing(find("a", [adapter("en4", "c", on: false)]))?.suggestion == nil)
        #expect(missing(find(nil, []))?.others == [] && missing(find("a", []))?.title == "USB LAN")
        #expect(missing(find("a", [other]))?.isReplaced == false)
        // Another one has its name. Nothing may go out there.
        #expect(missing(find("a", [adapter("en8", "b")]))?.isReplaced == true)
    }

    @Test("It looks when something is plugged in, and again and again only while something is missing")
    func looks() {
        var search = AdapterSearch()
        let setup = setup("a")
        #expect(search.isDue(setup, number: 4, at: 0))
        search.looked(setup, number: 4, at: 0, isFine: true)
        #expect(!search.isDue(setup, number: 4, at: 3600 * FrameTime.second))
        #expect(search.isDue(setup, number: 0, at: 1) && search.isDue(self.setup("b"), number: 4, at: 1))
        search.looked(setup, number: 0, at: 0, isFine: false)
        #expect(!search.isDue(setup, number: 0, at: FrameTime.second))
        #expect(search.isDue(setup, number: 0, at: 2 * FrameTime.second))
    }

    @Test("A number stands in the setup, and not the hardware address. Old setups can still be read")
    func stored() throws {
        let number = WiredInterface.number("00:00:5E:00:53:01")
        #expect(number == WiredInterface.number("00:00:5e:00:53:01") && number.count == 16)
        #expect(number != WiredInterface.number("00:00:5e:00:53:02") && !number.contains("5e0053"))
        let folder = TestFolder()
        for hardware in [nil, number] {
            try folder.store.save(setup(hardware))
            #expect(folder.store.load() == .found(setup(hardware)))
            let file = folder.store.folder.appending(path: "setup.json")
            let text = try String(contentsOf: file, encoding: .utf8)
            #expect(text.contains("interfaceHardware") == (hardware != nil))
        }
        // Nobody notices that it has learned something.
        #expect(setup(nil).isSameWork(as: setup(number)))
        // Those of this computer are all different, or do not say who they are.
        let real = WiredInterface.all().compactMap(\.hardware)
        #expect(Set(real).count == real.count && real.allSatisfy { $0.count == 16 })
    }

    /// An engine that looks for its adapter. The card and the network do not exist.
    private final class Stage {
        let folder = TestFolder()
        let (card, network, desk) = (PretendedCard(), PretendedNetwork(), PretendedDesk())
        let engine: Engine

        init(_ setup: Setup, _ sockets: Sockets) throws {
            network.change { ($0.listensFor, $0.clock) = (0, PretendedNetwork.clock) }
            card.change { $0.driver = CardState.Driver(name: setup.name, channels: setup.channels) }
            try folder.store.save(setup)
            engine = Engine(
                folder.store,
                Worker.Parts(
                    card: card, openOutlet: { [network, desk] in network.open($0) { desk.maySend } },
                    openInlet: network.listen, openSearch: network.search,
                    flows: { [card] _, _ in card.isOpen }, desk: desk),
                diary: Diary(folder: folder.store.folder), adapters: sockets.place)
            engine.start()
        }

        var works: Bool { engine.report.light == .green && engine.report.missingAdapter == nil }

        func until(_ isTrue: () -> Bool) -> Bool {
            for _ in 0..<1000 {
                card.giveNothing()
                if isTrue() { return true }
                usleep(10_000)
            }
            return false
        }
        var diary: String {
            engine.stop()
            let file = folder.store.folder.appending(path: "Tonewire.log")
            return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
    }

    @Test("The whole engine: it learns, follows its adapter to another name, and waits if that is gone")
    func engine() throws {
        let secret = WiredInterface.number("00:00:5e:00:53:01")
        let sockets = Sockets(adapter("en8", secret), adapter("en5", "b"))
        let stage = try Stage(setup(nil), sockets)
        #expect(stage.until { stage.engine.setup?.interfaceHardware == secret })
        #expect(stage.until { stage.engine.report.light == .green })
        #expect(stage.until { stage.folder.store.load() == .found(stage.engine.setup!) })
        let opened = stage.network.now.outlets
        let asked = sockets.asked
        usleep(2_500_000)
        #expect(sockets.asked == asked, "It looks although nothing has changed")
        #expect(stage.network.now.outlets == opened, "Learning has interrupted the sound")

        // Pulled out. It says so, suggests the only one with a cable, and takes nothing by itself.
        sockets.plug(adapter("en5", "b"), adapter("en4", "c", on: false))
        stage.network.change { $0.problem = .noInterface }
        #expect(stage.until { stage.engine.report.missingAdapter != nil })
        let report = stage.engine.report
        #expect(report.light == .orange(.network(.noInterface)))
        #expect(report.missingAdapter?.suggestion?.id == "en5")
        usleep(2_500_000)
        #expect(stage.engine.setup?.interface == "en8" && stage.engine.report.missingAdapter?.others.count == 2)

        // Plugged in elsewhere: the same one, so nobody has to do anything.
        sockets.plug(adapter("en5", "b"), adapter("en11", secret))
        stage.network.change { $0.problem = nil }
        #expect(stage.until { stage.engine.setup?.interface == "en11" })
        #expect(stage.until { stage.works })

        // Another one has its name. Nothing goes out there.
        #expect(stage.network.now.interface == "en11")
        stage.network.change { $0.problem = .noInterface }
        sockets.plug(adapter("en11", "b"))
        #expect(stage.until { stage.engine.report.missingAdapter != nil })
        #expect(stage.until { stage.network.now.interface == "" }, "It sends into another adapter")
        #expect(stage.engine.report.setup?.interface == "en11" && !stage.engine.report.light.isWorking)

        // Somebody chooses it. Everything else stays.
        stage.network.change { $0.problem = nil }
        try stage.engine.change(to: adapter("en11", "b", title: "New"))
        #expect(stage.until { stage.works })
        let new = stage.engine.setup
        #expect(new?.interfaceHardware == "b" && new?.interfaceTitle == "New" && new?.id == setup(nil).id)
        let diary = stage.diary
        #expect(diary.contains("has another name now: en11, and not en8"))
        #expect(!diary.contains(secret), "The log says which adapter it is")
    }

    @Test("Where the program was when it ended is there once, and only whole") func left() throws {
        let folder = TestFolder()
        #expect(folder.store.takeLeft() == nil)
        let place = LeftPlace(
            interface: "en8", network: "abc", address: 7, time: 1, slept: 2, boot: "x", link: nil)
        try folder.store.save(setup(nil))
        folder.store.leave(place)
        #expect(folder.store.takeLeft() == place && folder.store.takeLeft() == nil)
        folder.store.leave(place)
        folder.store.leave(nil)
        #expect(folder.store.takeLeft() == nil)
        try Data("{}".utf8).write(to: folder.store.folder.appending(path: "left.json"))
        #expect(folder.store.takeLeft() == nil)
    }
}
