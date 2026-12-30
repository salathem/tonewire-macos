// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

private let second = FrameTime.second

/// The healer together with a worker, in artificial time. Everything that can hang does.
@Suite struct HealerTests {
    private enum Cure: CaseIterable { case part, engine }

    private final class Patient {
        let bench = Bench()
        var healer = Healer()
        var steps: [(time: Double, step: Healer.Step)] = []
        /// What hangs, and what has to begin anew until it works again.
        var faults: [Healer.Part: Cure] = [:]
        private var last: Int64 = 0

        /// `false`: it still does not work after so many seconds.
        @discardableResult func run(_ seconds: Double, until isDone: () -> Bool = { false }) -> Bool {
            let end = bench.now + Int64(seconds * 1e9)
            while bench.now < end {
                bench.network.change { $0.isStill = faults[.sending] != nil }
                bench.card.change { $0.isMute = faults[.card] != nil }
                bench.desk.change {
                    ($0.isDeaf, $0.isRecognising) = (faults[.clock] != nil, faults[.network] != nil)
                }
                bench.run(0.25)
                if bench.now - last >= second { look() }
                if isDone() { return true }
            }
            return false
        }

        private func look() {
            last = bench.now
            let situation = bench.worker.situation
            guard let step = healer.step(situation, at: bench.now) else { return }
            steps.append((bench.seconds, step))
            switch step {
            case .reopen(let part):
                #expect(situation.parts[part]?.isMissing == true)
                if faults[part] == .part { faults[part] = nil }
                bench.worker.reopen(part)
            case .restartEngine:
                #expect(!situation.isUseful)
                faults = [:]
                bench.restartEngine()
            }
        }

        var works: Bool { bench.report.isSending && bench.light == .green && faults.isEmpty }
    }

    @Test("The mildest step first, and longer and longer pauses. After that somebody has to look") func ladder() {
        var (healer, times) = (Healer(), [Int]())
        let ill = Healer.Situation(parts: [.sending: .missing(patience: 10 * second)])
        for time in 0..<3000 {
            guard let step = healer.step(ill, at: Int64(time) * second) else { continue }
            #expect(step == (times.isEmpty ? .reopen(.sending) : .restartEngine(.sending)))
            #expect(healer.state == (times.count < 2 ? .reconnecting : .gaveUp))
            times.append(time)
        }
        #expect(times == [10, 40, 160, 760, 1360, 1960, 2560])
        // Something else works. Then only the part itself ever begins anew.
        var other = Healer()
        let useful = Healer.Situation(parts: ill.parts, isUseful: true)
        #expect((0..<3000).compactMap { other.step(useful, at: Int64($0) * second) }
            == Array(repeating: .reopen(.sending), count: 7))
        // Something appears: at once, but only the mildest step.
        var news = ill
        news.marks = [.clock]
        #expect(healer.step(news, at: 3000 * second) == nil)
        #expect(healer.step(news, at: 3002 * second) == .reopen(.sending))
        // Healed. After a minute everything is forgotten.
        for time in 3003..<3070 { _ = healer.step(Healer.Situation(), at: Int64(time) * second) }
        #expect(healer.state == .calm && healer.step(ill, at: 3070 * second) == nil)
        #expect(healer.step(ill, at: 3080 * second) == .reopen(.sending))
    }

    @Test("What comes and goes by itself is left alone") func neverInTheWay() {
        let patient = Patient()
        let bench = patient.bench
        #expect(patient.run(20) { patient.works })
        for _ in 0..<5 {
            bench.card.change { $0.restart() }
            patient.run(3)
            bench.card.change { $0.isLoaded = true }
            bench.desk.change { $0.here = nil }
            patient.run(200)
            bench.desk.change { ($0.here, $0.hasOther) = (PretendedDesk.home.id, false) }
            patient.run(100)
            bench.desk.change { $0.hasOther = true }
            patient.run(100)
        }
        #expect(patient.steps.isEmpty && patient.works && bench.network.now.outlets == 1)
    }

    @Test("Whatever hangs, it is healed, and the clock never disturbs the sound",
        arguments: [Healer.Part.sending, .card, .network, .clock])
    func heals(_ part: Healer.Part) {
        for cure in Cure.allCases where part != .clock || cure == .part {
            let patient = Patient()
            patient.faults[part] = cure
            #expect(patient.run(cure == .part ? 110 : 150) { patient.works }, "\(part) \(cure)")
            #expect(patient.steps.count == (cure == .part ? 1 : 2), "\(part) \(cure)")
            if part == .clock { #expect(patient.bench.network.now.outlets == 1) }
        }
    }

    @Test("Where somebody has to decide, nothing ever begins anew") func neverForPeople() {
        let changes: [(Bench) -> Void] = [
            { $0.desk.move(to: PretendedDesk.new) }, { $0.desk.answer(sends: false) },
            { $0.setup?.sends = false }, { $0.setup = nil }, { $0.desk.change { $0.here = nil } },
            { $0.card.change { ($0.permission, $0.answer) = (.denied, .denied) } },
            { $0.card.change { ($0.permission, $0.answer) = (.undecided, nil) } },
            { $0.card.change { ($0.isInstalled, $0.isLoaded) = (false, false) } },
            { $0.network.change { $0.taken = [address("239.69.10.1"): 1] } },
        ]
        for (i, change) in changes.enumerated() {
            let patient = Patient()
            change(patient.bench)
            patient.run(3600)
            #expect(patient.steps.isEmpty, "\(i): \(patient.steps)")
        }
    }

    /// Cable, address, network, clock, card, permission and sleep in every order, with pauses, and with
    /// everything hanging now and then.
    @Test("At random: in the end it sends where it may, and never where it may not") func atRandom() {
        var random = SeededRandom(3)
        for round in 0..<100 {
            let patient = Patient()
            let bench = patient.bench
            for _ in 0..<Int.random(in: 1...12, using: &random) {
                switch Int.random(in: 0..<12, using: &random) {
                case 0: bench.desk.change { $0.here = nil }
                case 1: bench.desk.move(to: PretendedDesk.home)
                case 2: bench.desk.move(to: PretendedDesk.new)
                case 3: bench.desk.change { $0.lacksAddress.toggle() }
                case 4: bench.network.change { $0.problem = $0.problem == nil ? .noAddress : nil }
                case 5: bench.desk.change { $0.hasOther.toggle() }
                case 6: bench.card.change { $0.restart() }
                case 7: bench.card.change { $0.isLoaded = true }
                case 8: bench.card.change { ($0.permission, $0.answer) = (.undecided, nil) }
                case 9: bench.asleep += 100 * second
                default:
                    let part = [Healer.Part.sending, .card, .network, .clock].randomElement(using: &random)!
                    patient.faults[part] = part == .clock ? .part : Cure.allCases.randomElement(using: &random)!
                }
                patient.run([0.25, 2, 15, 45, 200, 700].randomElement(using: &random)!) {
                    let isHome = if case .allowed = bench.desk.place { true } else { false }
                    #expect(isHome || !bench.report.isSending, "\(round)")
                    return false
                }
            }
            // Now everything is there.
            bench.desk.move(to: PretendedDesk.home)
            bench.desk.change { ($0.lacksAddress, $0.hasOther) = (false, true) }
            bench.network.change { $0.problem = nil }
            bench.card.change { ($0.isLoaded, $0.permission) = (true, .granted) }
            #expect(patient.run(1300) { patient.works }, "\(round): \(bench.light) \(patient.faults)")
        }
    }
}
