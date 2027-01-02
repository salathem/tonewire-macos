// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

extension LoopbackTests {
    /// SPEC section 5: connecting, and what a listener shows about it.
    @Suite struct ReceptionTests {
        private let port = Loopback.freePort()
        private let one = Loopback.group(1)
        private let two = Loopback.group(2)

        // MARK: Streams come and go

        @Test("Section 5: a stream comes, goes and comes back") func comesAndGoes() async {
            let talkers = LoopbackTalkers(
                port: port, [one: TestTalker(ssrc: 1), two: TestTalker(channels: 2, ssrc: 2)])
            let listener = Listener([WantedStream(0, one, port), WantedStream(7, two, port, channels: 4)])
            defer { talkers.stop(); listener.receiver.stop() }
            #expect(listener.receiver.status.isEmpty && listener.receiver.delay == nil)
            listener.receiver.start()
            #expect(await until { listener.isPlaying() && listener.state(7) == .otherChannels(2) })
            #expect(await until { abs((listener.status()?.peak ?? 0) - 0.5) < 0.01 })
            // Only this one is checked again.
            listener.receiver.want([WantedStream(0, one, port), WantedStream(7, two, port, channels: 2)])
            #expect(await until { listener.isPlaying(7) })
            talkers.change(one) { $0.isOn = false }
            #expect(await until { listener.state() == .gone })
            // It is silent, and what was heard last does not go on.
            let gone = listener.sink.count
            // Long enough that it has joined the group again in the meantime.
            await pause(3)
            let entries = listener.sink.entries(from: gone)
            #expect(entries.count > 2000 && entries.allSatisfy { $0.channels[0] == 0 && $0.channels[7] == 2 })
            talkers.change(one) { $0.isOn = true }
            #expect(await until(1) { listener.isPlaying() })
            let (first, second) = (listener.status(), listener.status(7))
            #expect(first?.stream.lost == 0 && second?.stream.lost == 0 && second?.outages == 0)
            #expect(first?.outages == 1 && (first?.lastOutage ?? 0) > 3_900_000_000)
            listener.receiver.want([])
            #expect(listener.receiver.status.isEmpty)
            listener.receiver.stop()
            #expect(listener.receiver.status.isEmpty && listener.receiver.delay == nil)
        }

        /// Even if it looks the same, it is another stream. Nothing of the one before may stay.
        @Test func anotherStreamInTheSameSlot() async {
            let talker = TestTalker().with { $0.delay = { packet, _ in packet % 100 == 7 ? nil : 0.2 } }
            let talkers = LoopbackTalkers(port: port, [one: talker])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() && (listener.status()?.stream.lost ?? 0) > 0 })
            listener.receiver.want([WantedStream(0, two, port)])
            #expect(await until { listener.status() == ReceptionStatus() })
            await pause(1.2)
            #expect(listener.status() == ReceptionStatus())
        }

        @Test("Section 5: the four things a listener must show, and case 9") func fourStates() async {
            let groups = (0..<4).map { Loopback.group(30 + $0) }
            let talkers = LoopbackTalkers(port: port, [
                groups[1]: TestTalker(channels: 2, ssrc: 1, sound: { _, _ in 0 }),
                groups[2]: TestTalker(channels: 2, ssrc: 2, sound: sine(level: 0.9), bits: 16),
                groups[3]: TestTalker(channels: 2, ssrc: 3),
            ])
            let listener = Listener((0..<4).map { WantedStream($0, groups[$0], port, channels: 2) })
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until(8) {
                listener.state(0) == .searching && listener.state(1) == .silent
                    && listener.state(2) == .unreadable && listener.state(3) == .playing
            })
            // Whatever is in the wrong format is never heard (section 2).
            #expect(listener.sink.entries().allSatisfy { $0.channels[2] == 0 && $0.channels[0] == 0 })
            #expect((0..<4).allSatisfy { listener.status($0)?.problem == nil })
        }

        /// From the announcement to the sound.
        @Test("Section 4, case 5: neither a forged deletion nor a timeout stops a stream that plays")
        func forgedDeletion() async throws {
            let search = Search()
            let talkers = LoopbackTalkers(port: port, [one: TestTalker(channels: 2, payloadType: 96)])
            let sdp = Sample.sdp.with("239.69.10.1", one).with("5004", "\(port)")
            defer { search.finder.stop(); talkers.stop() }
            search.start()
            #expect(await search.send(Sample.sap(sdp)) { search.names == ["Monitor mix"] })
            let found = try #require(search.streams.first)
            let listener = Listener([try #require(WantedStream(slot: 0, found))])
            defer { listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            let begin = listener.sink.count
            #expect(await search.send(Sample.sap(sdp, first: 0x24)) { search.streams.isEmpty })
            #expect(await search.send(Sample.sap(sdp)) { search.names == ["Monitor mix"] })
            search.pretence.skip(7200)
            #expect(await until { search.streams.isEmpty })
            search.finder.stop()
            #expect(await until { listener.sink.count > begin + 1000 })
            #expect(listener.isPlaying() && listener.status()?.stream.lost == 0 && listener.joins == 1)
            #expect(listener.sink.entries(from: begin).allSatisfy { $0.channels[0] == 2 })
        }

        // MARK: Who sends

        /// The talker announces 96 and sends 99. That is only believed if it comes from the address that the
        /// announcement names. So the address of every packet must arrive the right way round.
        @Test("Section 2, case 8: the source address of every packet counts") func sourceAddress() async throws {
            let talkers = LoopbackTalkers(port: port, [one: TestTalker(channels: 2, payloadType: 99)])
            let announced = Announcement.Stream(
                name: "", group: one, port: port, channels: 2, rate: 48_000, format: .l24, payloadType: 96)
            func wanted(_ slot: Int, from source: UInt32) throws -> WantedStream {
                let expected = try #require(ExpectedStream(announced, announcedBy: source))
                return WantedStream(slot: slot, group: one, port: port, expected: expected)
            }
            let listener = Listener([
                try wanted(0, from: Loopback.address), try wanted(1, from: address("192.0.2.1")),
                try wanted(2, from: Loopback.address.byteSwapped),
            ])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            #expect(listener.status()?.stream.unannouncedPayloadType == 99)
            for slot in 1...2 { #expect(listener.state(slot) == .otherPayloadType(99)) }
            #expect(listener.sink.entries().allSatisfy { $0.channels[1] == 0 && $0.channels[2] == 0 })
        }

        // MARK: Joining

        @Test("Section 5: joins only on the chosen interface") func joinsOnlyOnTheChosenInterface() async throws {
            let group = Loopback.group(203)
            let listener = Listener([WantedStream(0, group, port)])
            defer { listener.receiver.stop() }
            #expect(Loopback.memberships(group) == [])
            listener.receiver.start()
            #expect(await until { !Loopback.memberships(group).isEmpty })
            #expect(Loopback.memberships(group) == [Loopback.interface])
            // Nothing comes, so it joins again after 3 s. Without a querier in the network a switch otherwise
            // forgets that somebody listens here.
            await pause(2)
            #expect(listener.joins == 1)
            #expect(await until(2) { listener.joins == 2 })
            #expect(Loopback.memberships(group) == [Loopback.interface])
            // When the stream is deleted, it no longer listens. Then it is there again.
            listener.receiver.want([])
            #expect(await until { Loopback.memberships(group).isEmpty })
            listener.receiver.want([WantedStream(5, group, port, channels: 1)])
            #expect(await until { Loopback.memberships(group) == [Loopback.interface] })
            listener.receiver.stop()
            #expect(await until { Loopback.memberships(group).isEmpty })
            // Without an interface nowhere.
            let socket = try GroupSocket(group: address(group), port: port)
            defer { socket.close() }
            #expect(throws: GroupSocket.Failure.self) { try socket.join(on: 0) }
            #expect(Loopback.memberships(group).isEmpty)
        }

        /// If the switch forgets that somebody listens here, it is only silent for a moment. A talker that is
        /// switched off still does not cause a flood.
        @Test func joinsAgainQuicklyAndThenLessOften() async {
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            await pause(0.3)
            #expect(listener.joins == 1)
            talkers.change(one) { $0.isOn = false }
            #expect(await until(0.8) { listener.joins == 2 })
            // Once more after one second and after three, and then only after five.
            await pause(6.5)
            #expect(listener.joins == 4)
            // It ran again: then it is urgent again.
            talkers.change(one) { $0.isOn = true }
            await pause(1.5)
            #expect(listener.isPlaying() && listener.joins == 4)
            talkers.change(one) { $0.isOn = false }
            #expect(await until(0.8) { listener.joins == 5 })
        }

        /// Every second nothing comes for 300 ms, as in the jams we have measured.
        @Test func aJamDoesNotCauseJoining() async {
            let talker = TestTalker().with { $0.delay = { packet, _ in packet % 1000 < 300 ? nil : 0.2 } }
            let talkers = LoopbackTalkers(port: port, [one: talker])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            await pause(4)
            #expect(listener.joins == 1 && listener.isPlaying())
        }

        // MARK: The cable

        /// Without a cable the interface is still there, but it has no address any more.
        @Test("Section 5: without a cable it is not the talker, and it plays again within 3 s")
        func cable() async {
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            let pretence = Pretence()
            let listener = Listener([WantedStream(0, one, port)], look: pretence.look)
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            // If something comes all the same, everything is fine.
            pretence.unplugCable()
            let looks = pretence.lookCount
            #expect(await until { pretence.lookCount >= looks + 2 })
            #expect(listener.isPlaying())
            talkers.change(one) { $0.isOn = false }
            #expect(await until { listener.status()?.problem == .noAddress })
            // Now it joins only every five seconds.
            #expect(await until(8) { listener.joins == 4 })
            // The cable is back: it says so at once, and not only after five seconds.
            pretence.plugIn()
            let since = HostClock.now
            #expect(await until(3) { listener.joins == 5 })
            #expect(listener.status()?.problem == nil && listener.state() == .gone)
            talkers.change(one) { $0.isOn = true }
            #expect(await until { listener.isPlaying() })
            #expect(HostClock.now - since < 3 * FrameTime.second)
        }

        /// An adapter that is unplugged takes the whole interface with it.
        @Test("Section 5: the interface is gone and comes back") func adapter() async {
            let one = Loopback.group(204)
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            let pretence = Pretence()
            let listener = Listener([WantedStream(0, one, port)], look: pretence.look)
            defer { talkers.stop(); listener.receiver.stop() }
            pretence.unplugAdapter()
            listener.receiver.start()
            #expect(await until { listener.status()?.problem == .noInterface })
            #expect(listener.joins == 0 && Loopback.memberships(one).isEmpty)
            pretence.plugIn()
            #expect(await until { listener.isPlaying() })
            talkers.change(one) { $0.isOn = false }
            pretence.unplugAdapter()
            #expect(await until { listener.status()?.problem == .noInterface })
            let joins = listener.joins
            pretence.plugIn()
            let since = HostClock.now
            #expect(await until { listener.status()?.problem == nil && listener.joins == joins + 1 })
            talkers.change(one) { $0.isOn = true }
            #expect(await until { listener.isPlaying() })
            #expect(HostClock.now - since < 3 * FrameTime.second)
        }

        // MARK: Problems

        @Test func whatDoesNotWorkHasAName() async {
            let missing = StreamReceiver(
                interface: "en99", streams: [WantedStream(0, one, port)], sink: RecordingSink())
            let wrong = Listener([
                WantedStream(0, "192.0.2.1", port), WantedStream(1, one, 0), WantedStream(2, "nonsense", port),
                WantedStream(8, one, port), WantedStream(-1, one, port), WantedStream(4, one, port),
                // The first one counts.
                WantedStream(4, "nonsense", port),
            ])
            defer { missing.stop(); wrong.receiver.stop() }
            missing.start()
            wrong.receiver.start()
            #expect(await until { missing.status[0]?.problem == .noInterface })
            #expect(await until { (0...2).allSatisfy { wrong.status($0)?.problem == .unusableTarget } })
            #expect(await until { wrong.joins == 1 })
            #expect(wrong.status(4) == ReceptionStatus() && Set(wrong.receiver.status.keys) == [0, 1, 2, 4])
            #expect(Loopback.memberships(one) == [Loopback.interface])
        }

        @Test func problemsKeepTheNumberOfTheSystem() {
            #expect(NetworkProblem(number: EADDRINUSE) == .portTaken)
            #expect(NetworkProblem(number: EACCES) == .notPermitted(EACCES))
            #expect(NetworkProblem(number: EPERM) == .notPermitted(EPERM))
            #expect(NetworkProblem(number: ENOBUFS) == .system(ENOBUFS))
        }

        // MARK: What the network does

        /// In the middle of a packet its neighbour overtakes it, and one of a hundred never comes.
        @Test("Case 10: 1 % lost and 1 % swapped, no clicks, and the losses are counted")
        func lostAndSwapped() async {
            let talker = TestTalker().with {
                $0.delay = { packet, _ in packet % 100 == 7 ? nil : packet % 100 == 50 ? 1.6 : 0.2 }
            }
            let talkers = LoopbackTalkers(port: port, [one: talker])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            let (lost, begin) = (listener.status()?.stream.lost ?? -1, listener.sink.count)
            #expect(await until(8) { listener.sink.count >= begin + 3000 })
            let missing = (listener.status()?.stream.lost ?? 0) - lost
            #expect((28...33).contains(missing), "\(missing)")
            #expect(listener.sink.largestStepHeard <= allowedStep(440, level: 0.5))
            #expect(listener.isPlaying() && listener.joins == 1)
        }

        @Test("Section 5, case 13: a talker comes back with a new SSRC, within 3 s and with a fade")
        func newTalker() async {
            let talkers = LoopbackTalkers(port: port, [one: TestTalker(ssrc: 1)])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            talkers.change(one) { $0.isOn = false }
            #expect(await until { listener.state() == .gone })
            let before = listener.sink.count
            let since = HostClock.now
            talkers.change(one) { ($0.isOn, $0.ssrc, $0.firstTimestamp) = (true, 2, 777_777) }
            #expect(await until { listener.isPlaying() && listener.sink.count > before + 100 })
            let first = listener.sink.entries(from: before).first { $0.channels[0] == 8 }
            #expect((first?.taken ?? .max) - since < 3 * FrameTime.second)
            #expect(listener.sink.largestStepHeard <= allowedStep(440, level: 0.5))
            #expect(listener.sink.sound.suffix(4800).contains { abs($0) > 0.49 })
        }

        /// First the network holds everything back for 300 ms, and then it all comes at once. Then everything is
        /// 300 ms late for two seconds, until it is on time again.
        @Test("Section 6, case 14: 300 ms late, then at once, and the delay goes back to normal")
        func late() async {
            let from = Atomic(Int.max)
            let isJam = Atomic(true)
            let talker = TestTalker().with {
                $0.delay = { packet, _ in
                    let late = packet - from.load(ordering: .relaxed)
                    if isJam.load(ordering: .relaxed) { return (0..<300).contains(late) ? Double(300 - late) : 0.2 }
                    return (0..<2000).contains(late) ? 300 : 0.2
                }
            }
            let talkers = LoopbackTalkers(port: port, [one: talker])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            func isNormal() -> Bool {
                listener.isPlaying() && (listener.receiver.delay ?? .max) < 5 * FrameTime.millisecond
            }
            listener.receiver.start()
            #expect(await until { isNormal() })
            for jam in [true, false] {
                isJam.store(jam, ordering: .relaxed)
                let start = talkers.packet.load(ordering: .relaxed) + 100
                from.store(start, ordering: .relaxed)
                #expect(await until { talkers.packet.load(ordering: .relaxed) > start + (jam ? 400 : 2400) })
                #expect(await until { isNormal() })
                let begin = listener.sink.count
                #expect(await until { listener.sink.count > begin + 500 })
                #expect(listener.sink.entries(from: begin).allSatisfy {
                    $0.channels[0] == 8 && $0.taken - $0.time < 10 * FrameTime.millisecond
                })
            }
            #expect(listener.status()?.stream.lost == 0)
            #expect(listener.sink.largestStepHeard <= allowedStep(440, level: 0.5))
        }

        // MARK: The real-time thread

        /// While the other thread is busy, as with a slow network card, a socket breaks and is always ready
        /// after that. So the real-time thread must not wait for it any more.
        @Test("Architecture: a socket that breaks does not keep the real-time thread busy")
        func breaksLater() async {
            let pretence = Pretence()
            let opened = Atomic(0)
            let (broken, breakIt) = BrokenSocket.breakingLater()
            let open: Reception.Open = { group, port throws(GroupSocket.Failure) in
                guard opened.add(1, ordering: .relaxed).newValue == 1 else {
                    return try GroupSocket(group: group, port: port)
                }
                return GroupSocket(wrapping: broken, group: group)
            }
            let listener = Listener([WantedStream(0, one, port)], look: pretence.look, open: open)
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            defer { talkers.stop(); pretence.allowLooks(.max); listener.receiver.stop() }
            pretence.allowLooks(1)
            listener.receiver.start()
            #expect(await until { pretence.lookCount == 2 && opened.load(ordering: .relaxed) == 1 })
            breakIt()
            await pause(0.2)
            let before = listener.turns
            await pause(1)
            // It has a look about every 50 ms. Otherwise it would be a hundred thousand times.
            let turns = listener.turns - before
            #expect((5...40).contains(turns), "\(turns)")
            pretence.allowLooks(.max)
            #expect(await until { listener.status()?.problem == .system(ECONNRESET) })
            // After that everything works by itself.
            #expect(await until(8) { listener.isPlaying() })
            #expect(opened.load(ordering: .relaxed) == 2)
        }

        /// The same with one that is broken from the beginning. Other streams keep the real-time thread awake, so
        /// it notices that before the other thread has told the system to watch this socket.
        @Test("Architecture: a socket that was never any good does not keep the real-time thread busy")
        func brokenFromTheBeginning() async {
            let pretence = Pretence()
            let opened = Atomic(0)
            let open: Reception.Open = { [one] group, port throws(GroupSocket.Failure) in
                guard group == address(one), opened.add(1, ordering: .relaxed).newValue == 1 else {
                    return try GroupSocket(group: group, port: port)
                }
                return GroupSocket(wrapping: BrokenSocket.new(), group: group)
            }
            var all = [one: TestTalker()]
            for i in 0..<4 {
                let delay = 0.1 + 0.25 * Double(i)
                all[Loopback.group(40 + i)] = TestTalker(channels: 1).with { $0.delay = { _, _ in delay } }
            }
            let others = (0..<4).map { WantedStream($0 + 1, Loopback.group(40 + $0), port, channels: 1) }
            let listener = Listener(others, look: pretence.look, open: open)
            let talkers = LoopbackTalkers(port: port, all)
            defer { talkers.stop(); pretence.allowLooks(.max); listener.receiver.stop() }
            func turns() async -> Int {
                let before = listener.turns
                await pause(1)
                return listener.turns - before
            }
            pretence.allowLooks(1)
            listener.receiver.start()
            #expect(await until { (1...4).allSatisfy { listener.isPlaying($0) } && pretence.lookCount == 2 })
            // It waits in the second look. After that it gets the new stream, and the third look is due at once.
            listener.receiver.want(others + [WantedStream(0, one, port)])
            let normal = await turns()
            await pause(1.2)
            pretence.allowLooks(2)
            #expect(await until { pretence.lookCount == 3 && opened.load(ordering: .relaxed) == 1 })
            let now = await turns()
            #expect(normal > 1000 && now < normal * 3 / 2, "\(normal) and then \(now)")
            pretence.allowLooks(.max)
            #expect(await until { listener.status()?.problem == .system(ENOTSOCK) })
            #expect(await until(8) { listener.isPlaying() })
            #expect(opened.load(ordering: .relaxed) == 2)
            // The others have not noticed anything.
            #expect((1...4).allSatisfy { listener.isPlaying($0) && listener.status($0)?.stream.lost == 0 })
        }

        /// One that never works is not opened again and again.
        @Test func brokenForever() async {
            let opened = Atomic(0)
            let open: Reception.Open = { [two] group, port throws(GroupSocket.Failure) in
                guard group == address(two) else { return try GroupSocket(group: group, port: port) }
                opened.add(1, ordering: .relaxed)
                return GroupSocket(wrapping: BrokenSocket.new(), group: group)
            }
            let listener = Listener([WantedStream(0, two, port), WantedStream(1, one, port)], open: open)
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { opened.load(ordering: .relaxed) == 1 })
            await pause(5)
            #expect((2...3).contains(opened.load(ordering: .relaxed)))
            #expect(listener.status()?.problem == .system(ENOTSOCK))
            // The other one does not notice.
            #expect(listener.isPlaying(1) && listener.status(1)?.stream.lost == 0)
        }

        /// If a socket were closed too early, its number could already belong to somebody else when the real-time
        /// thread reads it once more.
        @Test func aSocketIsClosedOnlyWhenNobodyReadsIt() async {
            let one = Loopback.group(205)
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.sink.letGo(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            #expect(await listener.sink.hold())
            listener.receiver.want([])
            await pause(0.5)
            #expect(Loopback.memberships(one) == [Loopback.interface])
            listener.sink.letGo()
            #expect(await until { Loopback.memberships(one).isEmpty })
        }

        /// Stopped and started again, while the sink is still busy with the last block.
        @Test func theSinkIsNeverCalledTwiceAtTheSameTime() async {
            let talkers = LoopbackTalkers(port: port, [one: TestTalker()])
            let listener = Listener([WantedStream(0, one, port)])
            defer { talkers.stop(); listener.sink.letGo(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            #expect(await listener.sink.hold())
            for _ in 0..<3 {
                listener.receiver.stop()
                listener.receiver.start()
            }
            // Long enough for a new one to play.
            await pause(2.5)
            #expect(listener.turns == 0 && listener.sink.overlaps.load(ordering: .relaxed) == 0)
            listener.sink.letGo()
            #expect(await until { listener.isPlaying() })
            #expect(listener.sink.overlaps.load(ordering: .relaxed) == 0)
        }

        /// Everything that can happen to it while it runs. Nothing of it may allocate or free memory.
        @Test("Architecture: the real-time thread allocates no memory") func neverAllocates() async throws {
            let pretence = Pretence()
            let isBroken = Atomic(false)
            let (two, three, four) = (Loopback.group(206), Loopback.group(3), Loopback.group(4))
            let talkers = LoopbackTalkers(port: port, [
                one: TestTalker(ssrc: 1), two: TestTalker(channels: 2, ssrc: 2),
                three: TestTalker(channels: 2, payloadType: 99, ssrc: 3),
            ])
            let announced = Announcement.Stream(
                name: "", group: three, port: port, channels: 2, rate: 48_000, format: .l24, payloadType: 96)
            let unannounced = WantedStream(
                slot: 2, group: three, port: port,
                expected: try #require(ExpectedStream(announced, announcedBy: Loopback.address)))
            let forged = WantedStream(
                slot: 3, group: three, port: port,
                expected: try #require(ExpectedStream(announced, announcedBy: address("192.0.2.1"))))
            let listener = Listener([WantedStream(0, one, port)], look: pretence.look) {
                group, port throws(GroupSocket.Failure) in
                guard isBroken.exchange(false, ordering: .relaxed) else {
                    return try GroupSocket(group: group, port: port)
                }
                return GroupSocket(wrapping: BrokenSocket.new(), group: group)
            }
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            let thread = listener.sink.thread.load(ordering: .relaxed)
            let begin = listener.sink.count
            var seen: Set<String> = []
            func note(_ name: String, _ isTrue: () -> Bool) async { if await until(6, isTrue) { seen.insert(name) } }
            let allocations = await AllocationCounter.count(on: thread) {
                // Streams come.
                let second = WantedStream(1, two, port, channels: 2)
                let all = [WantedStream(0, one, port), second, unannounced, forged]
                listener.receiver.want(all)
                await note("comes") { listener.isPlaying(1) && listener.isPlaying(2) }
                await note("forged") { listener.state(3) == .otherPayloadType(99) }
                // Rubbish on the port, and somebody else who sends there too.
                let target = LoopbackPost().target(one, port)
                for i in 0..<2000 {
                    let stranger = TestTalker(channels: 1, payloadType: UInt8(96 + i % 4), ssrc: 77)
                    let rubbish = [UInt8](repeating: UInt8(i & 255), count: i % 200)
                    target.send(i % 2 == 0 ? rubbish : stranger.bytes(0, 5))
                    if i % 20 == 0 { usleep(1000) }
                }
                await note("rubbish") { listener.isPlaying() }
                // The adapter goes and comes back, and so does the talker.
                pretence.unplugAdapter()
                talkers.change(one) { $0.isOn = false }
                await note("unplugged") { listener.status()?.problem == .noInterface && listener.state() == .gone }
                pretence.plugIn()
                talkers.change(one) { ($0.isOn, $0.ssrc, $0.firstTimestamp) = (true, 9, 5) }
                await note("back") { listener.isPlaying() }
                // A socket breaks.
                isBroken.store(true, ordering: .relaxed)
                listener.receiver.want(all + [WantedStream(5, four, port)])
                await note("broken") { listener.status(5)?.problem == .system(ENOTSOCK) }
                // Streams go.
                listener.receiver.want([WantedStream(0, one, port)])
                await note("goes") { Loopback.memberships(two).isEmpty }
            }
            #expect(allocations == 0)
            // Otherwise this test would prove nothing.
            #expect(seen == ["comes", "forged", "rubbish", "unplugged", "back", "broken", "goes"])
            #expect(listener.sink.count > begin + 2000)
            #expect(thread != 0 && listener.sink.thread.load(ordering: .relaxed) == thread)
            // And the counter does see something on another thread.
            let probe = Atomic<UInt>(0)
            let isCounting = Atomic(false)
            run("Allocates") {
                probe.store(AllocationCounter.currentThread, ordering: .releasing)
                while !isCounting.load(ordering: .acquiring) { usleep(1000) }
                var list: [[Int]] = []
                for i in 0..<100 { list.append([i, list.count]) }
                withExtendedLifetime(list) {}
                isCounting.store(false, ordering: .releasing)
            }
            #expect(await until { probe.load(ordering: .acquiring) != 0 })
            let counted = await AllocationCounter.count(on: probe.load(ordering: .acquiring)) {
                isCounting.store(true, ordering: .releasing)
                _ = await until { !isCounting.load(ordering: .acquiring) }
            }
            #expect(counted >= 100)
        }
    }
}
