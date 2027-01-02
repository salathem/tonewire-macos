// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

private typealias Device = LoopbackClocks.Device

extension LoopbackTests {
    /// SPEC section 7: following the clock of a network. Everything over the loopback interface, and never on
    /// the real ports.
    @Suite struct NetworkClockTests {
        private let today: Int64 = 1_798_761_600 * FrameTime.second

        /// How many milliseconds the clock that it reads is late. `nil`: it follows none.
        private func error(_ clock: NetworkClock, _ device: Device) -> Double? {
            let now = HostClock.now
            guard let reading = clock.reading(at: now), reading.isFresh else { return nil }
            let (frame, since) = FrameTime.frame(at: device.time(at: now))
            return (reading.clock.time(of: frame) + since - Double(now)) / 1e6
        }

        @Test("Finds a clock, loses it, and finds it again", arguments: [false, true])
        func findsAClock(isTwoStep: Bool) async throws {
            var device = Device(1, ahead: today, isOn: false)
            (device.clock.isTwoStep, device.ppm) = (isTwoStep, 40)
            let group = Loopback.group(isTwoStep ? 130 : 131)
            let clocks = LoopbackClocks([device], group: group)
            let clock = clocks.follower()
            defer { clocks.stop(); clock.stop() }
            #expect(clock.status == .searching && clock.reading(at: HostClock.now) == nil)
            clock.start()
            await pause(0.5)
            #expect(clock.status == .searching && clock.reading(at: HostClock.now) == nil)
            clocks.change(0) { $0.isOn = true }
            #expect(await until(3) { clock.status == .following(clocks.name(0)) })
            var most = 0.0
            for _ in 0..<40 {
                await pause(0.05)
                most = max(most, abs(try #require(error(clock, clocks[0]))))
            }
            #expect(most < 0.5, "\(most) ms")
            await pause(8)
            let later = abs(try #require(error(clock, clocks[0])))
            #expect(later < 0.3, "\(later) ms")
            // Its speed comes from a line along the earliest messages. macOS sometimes brings all of them up to
            // 1 ms late, after a test that works hard for example. Then the line needs more than ten seconds.
            func speed() -> Double {
                guard let reading = clock.reading(at: HostClock.now) else { return 0 }
                return (ClockEstimator.Clock.nominal / reading.clock.frameDuration - 1) * 1e6
            }
            let (soon, began) = (speed(), HostClock.now)
            // For two seconds without a break: a speed that jumps about passes the right one now and then.
            var right: Int64?
            #expect(await until(22) {
                guard abs(speed() - 40) < 10 else { right = nil; return false }
                let since = right ?? HostClock.now
                right = since
                return HostClock.now - since > 2 * FrameTime.second
            }, "\(speed()) ppm")
            print("""
                Network clock over the loopback: \(most.text(3)) ms at first, later \(later.text(3)) ms; \
                40 ppm read as \(soon.text(1)), and \((Double(HostClock.now - began) / 1e9).text(1)) s later \
                as \(speed().text(1))
                """)

            clocks.change(0) { $0.isOn = false }
            #expect(await until(3) { clock.status == .lost(clocks.name(0)) })
            // Its speed is still known.
            #expect(clock.reading(at: HostClock.now)?.isFresh == false)
            clocks.change(0) { $0.isOn = true }
            #expect(await until(3) { clock.status == .following(clocks.name(0)) })
            // It starts again, and counts from there.
            clocks.change(0) { $0.ahead = -HostClock.now }
            #expect(await until(2) { abs(error(clock, clocks[0]) ?? 99) < 0.5 })
            #expect(clock.status == .following(clocks.name(0)))
            clock.stop()
            #expect(clock.status == .searching && clock.reading(at: HostClock.now)?.isFresh != true)
            #expect(await until { Loopback.memberships(group).isEmpty })
        }

        @Test("The better clock counts, and when it stops, the other one") func twoClocks() async {
            var good = Device(2, ahead: today)
            good.clock.grandmaster.priority1 = 10
            let clocks = LoopbackClocks([good, Device(1, ahead: 500 * FrameTime.second)])
            let clock = clocks.follower()
            defer { clocks.stop(); clock.stop() }
            clock.start()
            #expect(await until { clock.status == .following(clocks.name(0)) })
            let first = clock.reading(at: HostClock.now)?.name
            await pause(1)
            #expect(clock.status == .following(clocks.name(0)) && abs(error(clock, clocks[0]) ?? 99) < 0.5)
            clocks.change(0) { $0.isOn = false }
            #expect(await until(3) { clock.status == .following(clocks.name(1)) })
            #expect(abs(error(clock, clocks[1]) ?? 99) < 0.5)
            // A sender has a number for each of them.
            let second = clock.reading(at: HostClock.now)?.name
            #expect(first != second && first.flatMap(clock.name) == clocks.name(0))
            #expect(second.flatMap(clock.name) == clocks.name(1) && clock.name(99) == nil)
        }

        /// Whoever let go of it does not have to stop it.
        @Test func endsWithItsOwner() async {
            let group = Loopback.group(132)
            let clocks = LoopbackClocks([], group: group)
            defer { clocks.stop() }
            do {
                let clock = clocks.follower()
                clock.start()
                #expect(await until { !Loopback.memberships(group).isEmpty })
            }
            #expect(await until { Loopback.memberships(group).isEmpty })
        }

        // MARK: What can go wrong

        @Test("No interface, no address, and then it works by itself") func cable() async {
            let (clocks, pretence) = (LoopbackClocks([Device(1, ahead: today)]), Pretence())
            let clock = clocks.follower(look: pretence.look)
            defer { clocks.stop(); clock.stop() }
            pretence.unplugAdapter()
            clock.start()
            #expect(await until { clock.status == .problem(.noInterface) })
            await pause(1)
            #expect(clock.status == .problem(.noInterface) && clock.joins == 0)
            pretence.plugIn()
            #expect(await until { clock.status == .following(clocks.name(0)) })
            pretence.unplugCable()
            #expect(await until { clock.status == .problem(.noAddress) })
            pretence.plugIn()
            #expect(await until { clock.status == .following(clocks.name(0)) })
        }

        /// A program that keeps one of the two ports for itself.
        @Test("The port is taken, and then free again", arguments: [0, 1]) func portTaken(which: Int) async {
            let clocks = LoopbackClocks([Device(1, ahead: today)])
            let clock = clocks.follower()
            defer { clocks.stop(); clock.stop() }
            let holder = socket(AF_INET, SOCK_DGRAM, 0)
            var place = Loopback.socketAddress(INADDR_ANY, clocks.ports[which])
            let works = withUnsafePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            #expect(works)
            clock.start()
            #expect(await until { clock.status == .problem(.portTaken) })
            await pause(2.5)
            #expect(clock.status == .problem(.portTaken))
            close(holder)
            #expect(await until(6) { clock.status == .following(clocks.name(0)) })
        }

        @Test("A socket that no longer hears anything is replaced") func brokenSocket() async {
            let clocks = LoopbackClocks([Device(1, ahead: today)])
            let last = Mutex<Int32>(-1)
            let clock = clocks.follower(change: {
                $0.open = { group, port throws(GroupSocket.Failure) in
                    let new = try NetworkClock.openSocket(group, port)
                    last.withLock { $0 = new.descriptor }
                    return new
                }
            })
            defer { clocks.stop(); clock.stop() }
            clock.start()
            #expect(await until { clock.status == .following(clocks.name(0)) })
            let broken = BrokenSocket.new()
            #expect(last.withLock { dup2(broken, $0) == $0 })
            close(broken)
            #expect(await until { clock.status == .problem(.system(ENOTSOCK)) })
            #expect(await until(6) { clock.status == .following(clocks.name(0)) })
        }

        /// A switch may forget who wants to hear a group.
        @Test func joinsAgainIfNothingComes() async {
            let clocks = LoopbackClocks([Device(1, ahead: today, isOn: false)])
            let clock = clocks.follower(change: { $0.joinAgainAfter = FrameTime.second })
            defer { clocks.stop(); clock.stop() }
            clock.start()
            #expect(await until { clock.joins >= 6 })
            clocks.change(0) { $0.isOn = true }
            #expect(await until { clock.status == .following(clocks.name(0)) })
            let before = clock.joins
            await pause(2)
            #expect(clock.joins == before)
        }

        /// Nothing is sent here, and it only listens on the loopback interface. But it shows that a program
        /// without special rights gets the real ports.
        @Test("The real ports and the real group") func theRealPorts() async {
            let usual = NetworkClock.Source(interface: "en99")
            #expect(usual.ports == [319, 320] && IPv4.text(usual.group) == "224.0.1.129" && usual.domain == 0)
            #expect(usual.joinAgainAfter == 30 * FrameTime.second && usual.look("en99") == nil)
            let nowhere = NetworkClock(interface: "en99")
            nowhere.start()
            #expect(await until { nowhere.status == .problem(.noInterface) })
            nowhere.stop()
            let clock = NetworkClock(interface: Loopback.interface)
            clock.start()
            #expect(await until { clock.joins == 2 })
            #expect(clock.status == .searching)
            clock.stop()
        }

        // MARK: Nobody notices it

        @Test("Never sends anything, and takes nothing away from others") func onlyListens() async throws {
            let clocks = LoopbackClocks([Device(1, ahead: today), Device(2, ahead: today)])
            let before = clocks.ports.map { Eavesdropper(LoopbackClocks.group, $0) }
            let (one, two) = (clocks.follower(), clocks.follower())
            defer { clocks.stop(); one.stop(); two.stop(); before.forEach { $0.stop() } }
            one.start()
            two.start()
            #expect(await until { [one, two].allSatisfy { $0.status == .following(clocks.name(0)) } })
            let after = clocks.ports.map { Eavesdropper(LoopbackClocks.group, $0) }
            defer { after.forEach { $0.stop() } }
            before.forEach { $0.forget() }
            await pause(3)
            for (i, heard) in (before + after).map(\.all).enumerated() {
                // Two devices, eight times per second, and two announcements each. Nobody else says anything.
                #expect((i % 2 == 0 ? 44...52 : 10...14).contains(heard.count), "\(i): \(heard.count)")
                #expect(heard.allSatisfy { heard in
                    let message = heard.bytes.withUnsafeBytes { PTPMessage($0) }
                    return [1, 2].contains((message?.sender.clock ?? 0) - TestClock.identity)
                })
            }
            #expect(one.status == .following(clocks.name(0)) && two.status == .following(clocks.name(0)))
        }

        // MARK: Reading from a real-time thread

        /// One writes as fast as it can, others read. Nobody may ever see one half of one clock and one of
        /// another.
        @Test("Architecture: never reads a mixture, takes no lock and no memory") func theBoard() async {
            let board = ClockBoard()
            #expect(board.read() == nil)
            let isOver = Atomic(false)
            let running = Atomic(3)
            let mixed = Atomic(0)
            let reads = Atomic(0)
            let allocations = Atomic(-1)
            run("Writer", isRealTime: false) {
                var i = 0
                while !isOver.load(ordering: .relaxed) {
                    i += 1
                    board.note(
                        ClockEstimator.Clock(
                            timestamp: UInt32(i), time: Int64(i) * 3, frameDuration: Double(i)),
                        name: i, isValidUntil: Int64(i))
                    // At its fastest, a clock is never written that often.
                    if i % 16 == 0 { usleep(1) }
                }
                running.subtract(1, ordering: .releasing)
            }
            for reader in 0..<2 {
                run("Reader", isRealTime: false) {
                    func read() {
                        guard let (clock, name, validUntil) = board.read() else { return }
                        reads.add(1, ordering: .relaxed)
                        let isWhole = clock.time == Int64(name) * 3 && clock.timestamp == UInt32(name)
                            && clock.frameDuration == Double(name) && validUntil <= Int64(name)
                        if !isWhole { mixed.add(1, ordering: .relaxed) }
                    }
                    if reader == 0 {
                        let count = AllocationCounter.count { for _ in 0..<300_000 { read() } }
                        allocations.store(count, ordering: .relaxed)
                    }
                    while !isOver.load(ordering: .relaxed) { read() }
                    running.subtract(1, ordering: .releasing)
                }
            }
            await pause(1)
            #expect(await until { allocations.load(ordering: .relaxed) >= 0 })
            isOver.store(true, ordering: .relaxed)
            #expect(await until { running.load(ordering: .acquiring) == 0 })
            #expect(mixed.load(ordering: .relaxed) == 0 && reads.load(ordering: .relaxed) > 300_000)
            #expect(allocations.load(ordering: .relaxed) == 0)
            board.expire()
            #expect(board.read()?.isValidUntil == .min)
        }
    }
}
