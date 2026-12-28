// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

private func name(_ number: UInt64) -> PTPClock {
    PTPClock(identity: TestClock.identity + number, domain: 0)!
}

/// A sound card that is not quite right.
private final class PretendedPace: PaceSource {
    private let value = Mutex<Double?>(nil)
    var speed: Double? { value.withLock(\.self) }
    func set(_ new: Double?) { value.withLock { $0 = new } }
}

extension LoopbackTests {
    /// SPEC section 7: being the clock of a network. Everything over the loopback interface, with a reach of
    /// zero, and never on the real ports.
    @Suite struct LeaderTests {
        private let clocks = LoopbackClocks([])
        private var ports: [UInt16] { clocks.ports }

        /// So many milliseconds somebody may be beside the true time of a leader. The most that was measured
        /// without a mistake was 0.094, and mistakes of 0.3 have to be found.
        private static let limit = 0.15

        /// A message of the leader names a time. How many milliseconds after it was the quickest of them
        /// here? It can be late, but never early. So this is a little above zero if the leader says the
        /// truth.
        private func quickest(_ ear: ClockEavesdropper, _ truth: TrueTime, since begin: Int64 = 0) -> Double {
            ear.all(from: 1).compactMap { one -> Double? in
                guard case .followUp(let sent) = one.message.content, one.heard.arrival > begin,
                      let host = truth.host(showing: sent)
                else { return nil }
                return Double(one.heard.arrival - host) / 1e6
            }.min() ?? 99
        }

        // MARK: The switch

        @Test("Off until somebody allows it, and then listens first") func offAtFirst() async throws {
            let (pretence, ear) = (LeaderPretence(), ClockEavesdropper(ports))
            let leader = LoopbackLeader.new(1, ports, pretence, listenFor: 1)
            defer { clocks.stop(); leader.stop(); ear.stop() }
            #expect(leader.status == .off)
            leader.start()
            await pause(2)
            #expect(leader.status == .off && ear.all().isEmpty)
            let begin = HostClock.now
            pretence.permit.allow(clock: true)
            #expect(await until(1) { if case .listening = leader.status { true } else { false } })
            #expect(await until { leader.status == .leading(name(1)) })
            await pause(1)
            let all = ear.all()
            let first = try #require(all.first)
            let time = try #require(ear.times(from: 1).first)
            #expect(first.heard.arrival - begin >= FrameTime.second)
            // First it only says who it is.
            #expect(first.message.content == .announce(PTPWriter.grandmaster(TestClock.identity + 1)))
            #expect(time - first.heard.arrival >= 290 * FrameTime.millisecond)
            #expect(all.allSatisfy { $0.heard.reach == 0 && $0.heard.typeOfService == 46 << 2 })
            // Every one of them says afterwards when it went out.
            let syncs = all.filter { $0.message.content == .sync(sent: nil) }.map(\.message.sequence)
            let sent = all.compactMap { one in
                if case .followUp = one.message.content { one.message.sequence } else { nil }
            }
            // If this computer was too busy, it leaves that out instead of saying something wrong.
            let missing = Set(syncs).symmetricDifference(sent).count
            #expect(syncs.count >= 7 && missing <= 2, "\(missing) of \(syncs.count)")
            // Off means silent.
            pretence.permit.allow(clock: false)
            await pause(0.05)
            ear.forget()
            await pause(1)
            #expect(ear.all().isEmpty && leader.status == .off)
        }

        @Test("Another network: silent at once, and listens first") func onlyThere() async {
            let (pretence, ear) = (LeaderPretence(), ClockEavesdropper(ports))
            let leader = LoopbackLeader.new(1, ports, pretence, isOn: true)
            defer { clocks.stop(); leader.stop(); ear.stop() }
            leader.start()
            #expect(await until { leader.status == .leading(name(1)) })
            pretence.permit.move(sound: true, clock: false)
            let moved = HostClock.now
            #expect(await until(1) { leader.status == .off })
            await pause(1.5)
            // What was already on its way may still arrive.
            #expect(ear.all().allSatisfy { $0.heard.arrival - moved < 5 * FrameTime.millisecond })
            // Into another network where it is allowed too: it listens first.
            ear.forget()
            pretence.permit.move(sound: true, clock: true)
            let back = HostClock.now
            #expect(await until { leader.status == .leading(name(1)) })
            #expect(HostClock.now - back >= 700 * FrameTime.millisecond)
            #expect(ear.all().allSatisfy { $0.heard.arrival - back >= 400 * FrameTime.millisecond })
            // Nobody has said for three seconds that everything is as before.
            pretence.permit.fallSilent(true)
            await pause(3.2)
            ear.forget()
            await pause(1)
            #expect(ear.all().isEmpty)
            pretence.permit.fallSilent(false)
            #expect(await until(7) { leader.status == .leading(name(1)) })
            pretence.unplugAdapter()
            ear.forget()
            await pause(1)
            ear.forget()
            await pause(1)
            #expect(ear.all().isEmpty)
            pretence.plugIn()
            #expect(await until(7) { leader.status == .leading(name(1)) })
        }

        @Test("Listens again after sleep") func afterSleep() async {
            let (pretence, ear) = (LeaderPretence(), ClockEavesdropper(ports))
            let leader = LoopbackLeader.new(1, ports, pretence, isOn: true)
            defer { clocks.stop(); leader.stop(); ear.stop() }
            leader.start()
            #expect(await until { leader.status == .leading(name(1)) })
            await pause(1)
            // It sleeps for an hour. The time of the network goes on, and nobody knows where the computer is
            // now.
            let before = ear.all(from: 1).compactMap { one in
                if case .followUp(let sent) = one.message.content { sent - one.heard.arrival } else { nil }
            }
            ear.forget()
            let woke = HostClock.now
            pretence.sleep(3600)
            #expect(await until { leader.status == .leading(name(1)) && ear.times(from: 1).count > 8 })
            // What went out just before that may still have been on its way. After it, nothing until it has
            // listened.
            let delays = ear.all().map { $0.heard.arrival - woke }
            let underway = delays.prefix { $0 < 20 * FrameTime.millisecond }
            #expect(underway.count <= 3 && delays.count > underway.count, "\(underway)")
            #expect((delays.dropFirst(underway.count).first ?? 0) >= 400 * FrameTime.millisecond)
            let after = ear.all(from: 1).compactMap { one in
                if case .followUp(let sent) = one.message.content { sent - one.heard.arrival } else { nil }
            }
            let ahead = Double((after.last ?? 0) - (before.last ?? 0)) / 1e9
            #expect(abs(ahead - 3600) < 0.001, "\(ahead)")
        }

        // MARK: Other clocks

        /// Nobody must ever give the time together with somebody else, and it must not jump when it is handed
        /// over.
        @Test("Another clock comes and goes: silent at once, and goes on with its time")
        func handsOver() async throws {
            var device = LoopbackClocks.Device(9, ahead: 5000 * FrameTime.second, isOn: false)
            // By the rules it would be worse than we are.
            (device.clock.grandmaster.priority1, device.ppm) = (255, 30)
            let clocks = LoopbackClocks([device])
            let truth = TrueTime()
            let leader = LoopbackLeader.new(1, clocks.ports, isOn: true) { $0.showTime = truth.note }
            let ear = ClockEavesdropper(clocks.ports)
            defer { clocks.stop(); leader.stop(); ear.stop() }
            leader.start()
            #expect(await until { leader.status == .leading(name(1)) })
            await pause(1)
            clocks.change(0) { $0.isOn = true }
            #expect(await until { leader.status == .following(name(9)) })
            await pause(0.3)
            let first = try #require(ear.times(from: 9).first)
            let last = try #require(ear.times(from: 1).last)
            #expect(last - first < 30 * FrameTime.millisecond, "\(Double(last - first) / 1e6) ms together")
            await pause(9)
            #expect(leader.status == .following(name(9)) && ear.times(from: 1).last == last)
            // It is switched off.
            clocks.change(0) { $0.isOn = false }
            let gone = try #require(ear.times(from: 9).last)
            #expect(await until { leader.status == .leading(name(1)) })
            #expect(await until { ear.times(from: 1).contains { $0 > gone } })
            await pause(1)
            let next = try #require(ear.times(from: 1).first { $0 > gone })
            // Three of its announcements must be missing. They came twice per second.
            #expect(next - gone >= 1500 * FrameTime.millisecond)
            var most = 0.0
            for _ in 0..<20 {
                let now = HostClock.now
                most = max(most, abs(Double((truth.shown(at: now) ?? 0) - clocks[0].time(at: now)) / 1e6))
                await pause(0.05)
            }
            let soon = quickest(ear, truth, since: gone)
            print("""
                Takes over the time of another clock: \(most.text(3)) ms beside it at most, and its quickest \
                message was here after \(soon.text(3)) ms
                """)
            #expect(most < Self.limit && (0..<Self.limit).contains(soon))
        }

        @Test("Two that are turned on in the same moment: one leads") func twoTogether() async {
            for _ in 0..<3 {
                let ear = ClockEavesdropper(ports)
                let leaders = [2, 1].map { LoopbackLeader.new($0, ports, isOn: true) }
                defer { leaders.forEach { $0.stop() }; ear.stop() }
                leaders.forEach { $0.start() }
                #expect(await until {
                    leaders.contains { if case .leading = $0.status { true } else { false } }
                })
                await pause(2.5)
                let states = leaders.map(\.status)
                #expect(states == [.following(name(1)), .leading(name(1))]
                    || states == [.leading(name(2)), .following(name(2))], "\(states)")
                // The other one has never given any time.
                #expect(ear.times(from: 1).isEmpty != ear.times(from: 2).isEmpty)
            }
            clocks.stop()
        }

        @Test("Somebody sets the clock of the computer: the time does not jump") func timeOfDay() async {
            let (pretence, clock) = (LeaderPretence(), clocks.follower())
            let leader = LoopbackLeader.new(1, ports, pretence, isOn: true)
            defer { clocks.stop(); clock.stop(); leader.stop() }
            clock.start()
            leader.start()
            #expect(await until { clock.status == .following(name(1)) })
            let before = clock.reading(at: HostClock.now)?.clock
            pretence.setTimeOfDay(5)
            await pause(3)
            let after = clock.reading(at: HostClock.now)
            #expect(pretence.timesAsked == 1 && after?.isFresh == true && leader.status == .leading(name(1)))
            if let before, let after = after?.clock {
                #expect(abs(before.time(of: after.timestamp) - Double(after.time)) < 300_000)
            }
        }

        // MARK: What others need

        @Test("Answers whoever asks for the way through the network") func answers() async throws {
            let (truth, ear) = (TrueTime(), ClockEavesdropper(ports))
            let leader = LoopbackLeader.new(1, ports, isOn: true) { $0.showTime = truth.note }
            defer { clocks.stop(); leader.stop(); ear.stop() }
            // Two more ears at the same port, one older than that of the leader and one newer. The system
            // hands a packet to one after the other and notes the time for each of them, and in between it
            // may do something else. So the leader has to say a time that lies between those of the two.
            func door() throws -> GroupSocket {
                let door = try GroupSocket(
                    group: address(LoopbackClocks.group), port: ports[0], localAddress: INADDR_ANY)
                try door.join(on: if_nametoindex(Loopback.interface))
                return door
            }
            let older = try door()
            defer { older.close() }
            func ask(_ number: UInt8, domain: UInt8 = 0) {
                let question: [UInt8] = [0x01, 0x02, 0x00, 0x2C, domain] + [UInt8](repeating: 0, count: 15)
                    + [0x00, 0x00, 0x5E, 0x00, 0x53, 0x09, 0x00, 0x00, 0x00, 0x03, 0x00, number, 0x01, 0x7F]
                    + [UInt8](repeating: 0, count: 10)
                LoopbackPost().target(LoopbackClocks.group, ports[0]).send(question)
            }
            leader.start()
            // As long as it does not lead, it says nothing.
            #expect(await until { if case .listening = leader.status { true } else { false } })
            ask(1)
            #expect(await until { leader.status == .leading(name(1)) })
            await pause(0.5)
            #expect(ear.others.isEmpty)
            let newer = try door()
            defer { newer.close() }
            ask(2, domain: 4)
            for number in 3...13 as ClosedRange<UInt8> {
                ask(number)
                await pause(0.05)
            }
            #expect(await until { ear.others.count == 11 })
            await pause(0.3)
            let answers = ear.others
            #expect(answers.count == 11 && answers.allSatisfy { $0.count == 54 && $0[0] == 9 })
            let packet = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.packetLimit, alignment: 16)
            let details = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.detailsLimit, alignment: 16)
            defer { packet.deallocate(); details.deallocate() }
            func questions(at door: GroupSocket) -> [UInt8: Int64] {
                var questions: [UInt8: Int64] = [:]
                while case .packet(let length, _, let arrival) = door.read(packet, details: details) {
                    // Its own `Sync` comes to this port as well.
                    if length == 44, packet[0] == 1, packet[4] == 0 { questions[packet[31]] = arrival }
                }
                return questions
            }
            let (one, other) = (questions(at: older), questions(at: newer))
            var between: [Double] = []
            for answer in answers {
                // It says when the question was there, in its own time.
                let seconds = answer[34..<40].reduce(Int64(0)) { $0 << 8 | Int64($1) }
                let rest = answer[40..<44].reduce(Int64(0)) { $0 << 8 | Int64($1) }
                let said = try #require(truth.host(showing: seconds * FrameTime.second + rest))
                let times = [try #require(one[answer[31]]), try #require(other[answer[31]])].sorted()
                #expect(times[0] <= said && said <= times[1], "\(said - times[0]) \(times[1] - said)")
                between.append(Double(times[1] - times[0]) / 1e6)
            }
            between.sort()
            let usual = between[between.count / 2]
            print("Between the two ears: usually \(usual.text(3)) ms, at most \(between.last!.text(3))")
            // If they were far apart, this would say nothing.
            #expect(usual < Self.limit)
        }

        @Test("The port is taken, and then free again") func portTaken() async {
            let holder = socket(AF_INET, SOCK_DGRAM, 0)
            var place = Loopback.socketAddress(INADDR_ANY, ports[1])
            #expect(withUnsafePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            })
            let leader = LoopbackLeader.new(1, ports, isOn: true)
            defer { clocks.stop(); leader.stop() }
            leader.start()
            #expect(await until { leader.status == .problem(.portTaken) })
            close(holder)
            #expect(await until { leader.status == .leading(name(1)) })
        }

        /// Nothing is started here.
        @Test func usualValues() {
            let usual = NetworkClockLeader.Setup(interface: "en99", permit: SendPermit())
            #expect(usual.ports == [319, 320] && IPv4.text(usual.group) == "224.0.1.129" && usual.domain == 0)
            #expect(usual.reach == 1 && usual.dscp == 46 && usual.listenFor == 12 * FrameTime.second)
            #expect(usual.introduceFor >= 2 * FrameTime.second && usual.listenLonger > 0)
            #expect(usual.look("en99") == nil && usual.slept() >= 0 && usual.identity == nil)
            let hardware = MACAddress([0, 0, 0x5E, 0, 0x53, 1])!
            #expect(NetworkClockLeader.identity(hardware) == 0x0000_5EFF_FE00_5301)
            let day = usual.timeOfDay() / FrameTime.second
            #expect((1_750_000_000...5_000_000_000).contains(day))
        }

        // MARK: All together

        /// A computer that leads and sends, and another one that follows and listens. In the end the clock
        /// runs at the speed of a sound card.
        @Test("Sender, leader and a second listener in the same time") func allTogether() async throws {
            let port = Loopback.freePort()
            let (group, pace) = (Loopback.audioGroup(1), PretendedPace())
            let (clock, second) = (clocks.follower(), clocks.follower())
            let truth = TrueTime()
            let leader = LoopbackLeader.new(1, ports, isOn: true) {
                ($0.pace, $0.showTime) = (pace, truth.note)
            }
            let speaker = Speaker { $0.clock = clock }
            let (here, ear) = (Eavesdropper(group, port), ClockEavesdropper(ports))
            let told = Eavesdropper(IPv4.text(SendTarget.announcementGroup), speaker.announcementPort)
            defer {
                clocks.stop(); clock.stop(); second.stop(); leader.stop(); speaker.sender.stop()
                here.stop(); ear.stop(); told.stop()
            }
            // Everything is switched on, and nobody has a clock yet.
            speaker.sender.begin(.test(group, port), from: TestSource(constant: 0.4))
            clock.start()
            second.start()
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            #expect(speaker.sender.status[7]?.pace == .own)
            leader.start()
            #expect(await until { leader.status == .leading(name(1)) })
            #expect(await until { speaker.sender.status[7]?.pace == .network(name(1)) })
            #expect(await until { second.status == .following(name(1)) })
            // Our own announcement names it, like the clock of a console.
            #expect(await until {
                told.all.last.map { String(decoding: $0.bytes, as: UTF8.self) }?
                    .contains("a=ts-refclk:\(name(1).name)\r\na=mediaclk:direct=0\r\n") == true
            })

            /// How many milliseconds the second listener is beside the true time of the leader, forty times,
            /// the smallest first. Both are asked about the same moment, so it does not matter how busy this
            /// computer is just then.
            func measure() async -> [Double] {
                var all: [Double] = []
                for _ in 0..<40 {
                    await pause(0.05)
                    let now = HostClock.now
                    guard let shown = truth.shown(at: now), let reading = second.reading(at: now),
                          reading.isFresh
                    else { return [99] }
                    let (frame, since) = FrameTime.frame(at: shown)
                    all.append((reading.clock.time(of: frame) + since - Double(now)) / 1e6)
                }
                return all.sorted()
            }
            func text(_ all: [Double]) -> String {
                "\(all[all.count / 2].text(3)) ms (\(all[0].text(3)) to \(all.last!.text(3)))"
            }
            await pause(8)
            let before = await measure()
            // Now it follows a sound card. All of them go along, and nobody hears anything.
            here.forget()
            pace.set(-17.6e-6)
            await pause(150)
            let begin = HostClock.now - 20 * FrameTime.second
            let after = await measure()
            let soon = quickest(ear, truth, since: begin)
            let speed = try #require(second.reading(at: HostClock.now)).clock.frameDuration
            let ppm = (ClockEstimator.Clock.nominal / speed - 1) * 1e6
            print("""
                A second listener over the loopback, beside the true time of the leader: \(text(before)), \
                and \(text(after)) after the pace has changed, which it reads as \(ppm.text(2)) ppm. The \
                quickest message of the leader was here after \(soon.text(3)) ms
                """)
            for all in [before, after] { #expect(all.allSatisfy { abs($0) < Self.limit }, "\(all)") }
            #expect((0..<Self.limit).contains(soon))
            #expect(abs(ppm + 17.6) < 1.5)
            #expect(leader.status == .leading(name(1)) && second.status == .following(name(1)))
            let all = here.all
            let gaps = all.indices.dropFirst()
                .map { all[$0].packet!.timestamp &- all[$0 - 1].packet!.timestamp &- 48 }.filter { $0 != 0 }
            // If this computer was too busy for a moment, a few packets are missing. But no timestamp jumps.
            #expect(gaps.count < 5 && gaps.allSatisfy { $0 < 24_000 } && all.count > 85_000, "\(gaps)")
            let quiet = all.filter { $0.samples().contains { $0 != 3_355_443 } }.count
            #expect(quiet <= 6 * gaps.count, "\(quiet) packets, \(gaps)")
        }
    }
}
