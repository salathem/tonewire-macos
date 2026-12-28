// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// Sound only goes out where somebody has allowed it (SPEC section 3). With a whole engine, a real
/// `NetworkWatch` and real packets, but only over the loopback. Which network that is, a test decides.
extension RoundTripTests {
    /// What the app stores, and gives back after the next start.
    private final class Memory: Sendable {
        private let networks = Mutex<[KnownNetwork]>([])
        var now: [KnownNetwork] { networks.withLock(\.self) }
        @Sendable func store(_ new: [KnownNetwork]) { networks.withLock { $0 = new } }
    }

    /// Everything that anybody could hear of us: the stream and its announcements.
    private final class Ears {
        private let all: [Listener]
        init(_ network: LoopbackNetwork, _ group: Int) {
            all = [
                Listener(address(LoopbackNetwork.group(group)), network.port),
                Listener(SendTarget.announcementGroup, network.announcementPort),
            ]
        }
        var count: Int { all.reduce(0) { $0 + $1.count } }
        var hearsSound: Bool { all[0].count > 0 }
        func forget() { all.forEach { $0.forget() } }
        func stop() { all.forEach { $0.stop() } }
    }

    @Test("Not one packet in a new network. After the answer it sends, and after a restart it asks nobody")
    func newNetwork() throws {
        let (network, memory) = (LoopbackNetwork(), Memory())
        let ears = Ears(network, 1)
        var one = try Computer(
            network, "Here", group: 1, channels: 2, desk: network.desk(store: memory.store))
        defer {
            one.end()
            ears.stop()
            network.close()
        }
        #expect(until { one.engine.report.light == .orange(.unknownNetwork) })
        usleep(hasThreadSanitizer ? 3_000_000 : 10_000_000)
        #expect(ears.count == 0 && !one.engine.report.isSending)
        #expect(until { memory.now.count == 1 && memory.now[0].sends == nil })
        // Programs play, and the window can show it.
        #expect(until { one.engine.takeLevels().contains { $0 > 0 } })

        #expect(one.desk?.answer(sends: true) == true)
        #expect(until { one.engine.report.isSending && ears.hearsSound })
        #expect(until { memory.now.map(\.sends) == [true] })
        one.end()
        usleep(600_000)

        // The computer starts anew, in the same network.
        ears.forget()
        one = try Computer(
            network, "Here", group: 1, channels: 2, desk: network.desk(memory.now, store: memory.store))
        #expect(until { ears.hearsSound } && one.engine.report.place == .allowed(memory.now[0]))
        one.desk?.answer(sends: false)
        #expect(until { one.engine.report.light == .off && !one.engine.report.isSending })
        one.end()
        usleep(800_000)

        // Not here: silent after the next start too, and without a question.
        ears.forget()
        one = try Computer(
            network, "Here", group: 1, channels: 2, desk: network.desk(memory.now, store: memory.store))
        #expect(until { one.engine.report.light == .off })
        usleep(3_000_000)
        #expect(ears.count == 0 && one.engine.report.light == .off)
    }

    @Test(
        "Between two networks, ten times: always the right answer, and never a packet in the wrong one"
    )
    func backAndForth() throws {
        let (network, memory) = (LoopbackNetwork(), Memory())
        let ears = Ears(network, 1)
        let one = try Computer(
            network, "Here", group: 1, channels: 2, desk: network.desk(store: memory.store))
        defer {
            one.end()
            ears.stop()
            network.close()
        }
        #expect(until { one.desk?.answer(sends: true) == true })
        #expect(until { ears.hearsSound })
        for round in 1...(hasThreadSanitizer ? 2 : 10) {
            // Somebody carries the computer into another network. That takes longer than a cable that is
            // only pulled for a moment, so its address is gone too.
            network.unplugAdapter()
            #expect(until { !one.engine.report.isSending })
            network.router = 2
            ears.forget()
            network.plugIn()
            let light = Light.orange(.unknownNetwork)
            #expect(until { one.engine.report.light == light }, "\(round): \(one.engine.report.light)")
            // The address is the same, so for a moment it may go on. How long that is, this tells. After
            // that not one packet more.
            let heard = ears.count
            ears.forget()
            usleep(300_000)
            #expect(ears.count == 0, "\(round)")
            print("Round \(round): \(heard) packets before it knew that this is another network")
            network.unplugAdapter()
            #expect(until { one.engine.report.light != light })
            network.router = 1
            network.plugIn()
            #expect(until { one.engine.report.isSending && ears.hearsSound }, "\(round)")
        }
        #expect(memory.now.map(\.sends) == [true, nil])
    }
}
