// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireEngine

/// What the engine says before about a change must be what it does then. In artificial time.
@Suite struct InterruptionTests {
    /// Everything that somebody could hear pausing.
    private struct Marks: Equatable {
        var outlets, inlets, openings, inputOpenings, names: Int
        var sendDelay, receiveDelay: Int64?

        init(_ bench: Bench) {
            let (card, network) = (bench.card.now, bench.network.now)
            (outlets, inlets) = (network.outlets, network.inlets)
            (openings, inputOpenings, names) = (card.openings, card.inputOpenings, card.names)
            sendDelay = bench.worker.sending?.toNetwork.minimumDelay
            receiveDelay = bench.worker.listening?.fromNetwork.shared(0).minimumDelay
        }
    }

    /// Both directions play, and somebody uses the card.
    private func bench(_ setup: Setup) throws -> Bench {
        let bench = Bench(setup)
        bench.network.announce("S1", "239.69.40.1", session: 1)
        try bench.incoming.add(bench.network.now.found[0], setup)
        bench.card.change { $0.programs = [Program(process: 1)] }
        bench.run(20)
        #expect(bench.light == .green && bench.report.incoming.map(\.state) == [.playing])
        return bench
    }

    private func says(_ bench: Bench, _ new: Setup, _ report: Report? = nil) -> Interruption? {
        let old = bench.setup!
        return Interruption(
            Restart(from: old, to: new, bench.incoming), from: old, to: new, report ?? bench.report)
    }

    @Test("For all kinds of changes: what it says before is what it does", arguments: 1...6)
    func tellsTheTruth(_ seed: UInt64) throws {
        var random = SeededRandom(seed)
        var counts: [String: Int] = [:]
        for _ in 0..<40 {
            var setup = Setup.test(channels: 8)
            setup.sends = Int.random(in: 0..<4, using: &random) > 0
            let bench = try bench(setup)
            var new = setup
            switch Int.random(in: 0..<9, using: &random) {
            case 0: new.channels = [2, 8, 16].randomElement(using: &random)!
            case 1: new.name = "Other"
            case 2: new.firstGroup += 16
            case 3: new.port = 5006
            case 4: new.interface = "en8"
            case 5: new.interfaceTitle = "Other"
            case 6: new.sendDelay = [10, 11, 50, 3].randomElement(using: &random)!
            case 7: new.receiveDelay = [10, 11, 50, 3].randomElement(using: &random)!
            default: break
            }
            if Bool.random(using: &random) { new.sendDelay = 10 + Int.random(in: 0...2, using: &random) }
            let said = says(bench, new)
            let before = Marks(bench)
            (bench.setup, bench.mayRename) = (new, new.name != setup.name)
            let began = bench.now
            bench.run(0.5)
            let isAnew = Marks(bench).outlets != before.outlets
            let back = bench.until(30) {
                bench.light == .green && bench.report.isSending == new.sends
                    && bench.report.incoming.map(\.state) == [.playing]
            }
            let (after, seconds) = (Marks(bench), Double(bench.now - began) / 1e9)
            #expect(back != nil, "\(new)")
            switch said {
            case nil:
                var same = after
                // Nothing goes out, so its delay does not matter. It is there only for the next time.
                if !new.sends { (same.sendDelay, same.outlets) = (before.sendDelay, before.outlets) }
                #expect(same == before && seconds < 1, "\(setup) \(new)")
            case .moment:
                // Whoever only listens has to fetch the streams again if the card or the cable is another
                // one.
                #expect(!isAnew || !setup.sends, "\(new)")
                #expect(after != before && seconds < 3, "\(seconds) \(new)")
            case .seconds(15):
                #expect(isAnew && setup.sends && seconds > 10 && seconds < 17.5, "\(seconds) \(new)")
            default: Issue.record("Nobody has ever measured \(said!)")
            }
            counts["\(said.map { "\($0)" } ?? "nothing")", default: 0] += 1
        }
        print("Changes and what the engine said: \(counts)")
        #expect(counts.count == 3)
    }

    @Test("Nobody plays or records, or nothing works yet: no question") func nobodyWouldHearIt() throws {
        let bench = try bench(.test(channels: 8))
        var new = bench.setup!
        new.channels = 16
        var report = bench.report
        #expect(says(bench, new, report) == .seconds(15))
        // Only the levels show that somebody plays.
        report.programs = []
        #expect(says(bench, new, report) == nil)
        report.isSounding = true
        #expect(says(bench, new, report) == .seconds(15))
        report.isSending = false
        #expect(says(bench, new, report) == nil)
        // Whoever records hears what comes in.
        report.programs = [Program(process: 1)]
        #expect(says(bench, new, report) == .moment)
        report.incoming[0].state = .missing
        #expect(says(bench, new, report) == nil)
    }

    @Test("Only listening from now on: that ends by a choice, and what comes in plays on")
    func onlyListensFromNowOn() throws {
        let bench = try bench(.test(channels: 8))
        var new = bench.setup!
        new.sends = false
        #expect(says(bench, new) == nil)
        let before = bench.network.now.inlets
        bench.setup = new
        bench.run(0.5)
        #expect(bench.network.now.inlets == before && bench.report.incoming.map(\.state) == [.playing])
        // The other way round nothing pauses either: only something new begins.
        new.sends = true
        #expect(says(bench, new) == nil)
    }

    @Test("A stream with a delay of its own does not mind the one of all others") func ownDelay() throws {
        let bench = try bench(.test(channels: 8))
        var new = bench.setup!
        new.receiveDelay = 11
        #expect(says(bench, new) == .moment)
        bench.incoming.change(delay: 10, of: 0)
        bench.run(1)
        #expect(says(bench, new) == nil)
        // But if the card needs other blocks for it, that is a pause for everybody.
        new.receiveDelay = 3
        #expect(says(bench, new) == .moment)
    }
}
