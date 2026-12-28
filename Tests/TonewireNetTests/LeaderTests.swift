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

        // MARK: The switch

        @Test("Off until somebody turns it on, and then listens first") func offAtFirst() async throws {
            let ear = ClockEavesdropper(ports)
            let leader = LoopbackLeader.new(1, ports, listenFor: 1)
            defer { clocks.stop(); leader.stop(); ear.stop() }
            // Before it runs there is no network where anybody could turn it on.
            #expect(!leader.turnOn() && leader.status == .off && leader.networks.isEmpty)
            leader.start()
            await pause(2)
            #expect(leader.status == .off && ear.all().isEmpty)
            let begin = HostClock.now
            #expect(leader.turnOn() && leader.networks == ["home"] && leader.canBeRemembered)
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
            leader.turnOff()
            await pause(0.05)
            ear.forget()
            await pause(1)
            #expect(ear.all().isEmpty && leader.status == .off && leader.networks.isEmpty)
        }

        @Test("Only in the network where it was turned on") func onlyThere() async {
            let pretence = LeaderPretence()
            let ear = ClockEavesdropper(ports)
            let leader = LoopbackLeader.new(1, ports, pretence, networks: ["home"])
            defer { clocks.stop(); leader.stop(); ear.stop() }
            leader.start()
            #expect(await until { leader.status == .leading(name(1)) })
            // The same cable, but another router.
            pretence.network("hall")
            #expect(await until(1) { leader.status == .off })
            await pause(0.05)
            ear.forget()
            await pause(1.5)
            #expect(ear.all().isEmpty && leader.networks == ["home"])
            // Home again: it listens first.
            pretence.network("home")
            let back = HostClock.now
            #expect(await until { leader.status == .leading(name(1)) })
            #expect(HostClock.now - back >= 700 * FrameTime.millisecond)
            // Without a cable, although the address is still there.
            pretence.unplugCable()
            #expect(await until(1) { leader.status == .problem(.noAddress) })
            await pause(0.05)
            ear.forget()
            await pause(1)
            #expect(ear.all().isEmpty)
            pretence.network("home")
            #expect(await until { leader.status == .leading(name(1)) })
            pretence.unplugAdapter()
            #expect(await until(1) { leader.status == .problem(.noInterface) && !leader.turnOn() })
            pretence.plugIn()
            #expect(await until { leader.status == .leading(name(1)) })
        }

        /// Nobody can tell one network without a router from another one. So there it never begins by itself.
        @Test("Without a router it only counts for now") func withoutARouter() async {
            let pretence = LeaderPretence()
            pretence.network(nil)
            let leader = LoopbackLeader.new(1, ports, pretence)
            defer { clocks.stop(); leader.stop() }
            leader.start()
            #expect(await until { leader.turnOn() })
            #expect(!leader.canBeRemembered && leader.networks.isEmpty)
            #expect(await until { leader.status == .leading(name(1)) })
            pretence.unplugCable()
            #expect(await until(1) { leader.status == .off })
            pretence.network(nil)
            await pause(2)
            #expect(leader.status == .off)
            // After a new cable, macOS needs a moment to find out where it is. That is no other network.
            #expect(leader.turnOn())
            #expect(await until { leader.status == .leading(name(1)) })
            pretence.network("hall")
            #expect(await until { leader.networks == ["hall"] })
            #expect(leader.status == .leading(name(1)))
            // And if the router is switched off for a while, nothing changes either.
            pretence.network(nil)
            await pause(1)
            #expect(leader.status == .leading(name(1)) && leader.networks == ["hall"])
        }

        @Test("Never over Wi-Fi, and listens again after sleep") func wiFiAndSleep() async {
            let pretence = LeaderPretence()
            let ear = ClockEavesdropper(ports)
            pretence.becomeWiFi(true)
            let leader = LoopbackLeader.new(1, ports, pretence, networks: ["home"])
            defer { clocks.stop(); leader.stop(); ear.stop() }
            leader.start()
            #expect(await until { leader.status == .problem(.wiFi) })
            await pause(1.5)
            #expect(ear.all().isEmpty && !leader.turnOn())
            pretence.becomeWiFi(false)
            #expect(await until(7) { leader.status == .leading(name(1)) })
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
            let leader = LoopbackLeader.new(1, clocks.ports, networks: ["home"])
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
            let off = ear.all(from: 1).compactMap { one -> Double? in
                guard case .followUp(let sent) = one.message.content, one.heard.arrival > gone
                else { return nil }
                return Double(sent - clocks[0].time(at: one.heard.arrival)) / 1e6
            }
            let most = off.map(abs).max() ?? 99
            print("Takes over the time of another clock: \(most.text(3)) ms beside it at most")
            #expect(off.count >= 7 && most < 0.5)
        }

        @Test("Two that are turned on in the same moment: one leads") func twoTogether() async {
            for _ in 0..<3 {
                let ear = ClockEavesdropper(ports)
                let leaders = [2, 1].map { LoopbackLeader.new($0, ports, networks: ["home"]) }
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
            let leader = LoopbackLeader.new(1, ports, pretence, networks: ["home"])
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
            let (leader, ear) = (LoopbackLeader.new(1, ports, networks: ["home"]), ClockEavesdropper(ports))
            defer { clocks.stop(); leader.stop(); ear.stop() }
            func ask(_ number: UInt8, domain: UInt8 = 0) -> Int64 {
                let question: [UInt8] = [0x01, 0x02, 0x00, 0x2C, domain] + [UInt8](repeating: 0, count: 15)
                    + [0x00, 0x00, 0x5E, 0x00, 0x53, 0x09, 0x00, 0x00, 0x00, 0x03, 0x00, number, 0x01, 0x7F]
                    + [UInt8](repeating: 0, count: 10)
                LoopbackPost().target(LoopbackClocks.group, ports[0]).send(question)
                return HostClock.now
            }
            leader.start()
            // As long as it does not lead, it says nothing.
            #expect(await until { if case .listening = leader.status { true } else { false } })
            _ = ask(1)
            #expect(await until { leader.status == .leading(name(1)) })
            await pause(0.5)
            #expect(ear.others.isEmpty)
            _ = ask(2, domain: 4)
            let asked = ask(3)
            #expect(await until { ear.others.count == 1 })
            await pause(0.3)
            let answer = try #require(ear.others.first)
            #expect(ear.others.count == 1 && answer.count == 54 && answer[0] == 9 && answer[31] == 3)
            // In the time that it also gives in its other messages.
            let sent = ear.all(from: 1).compactMap { one -> Int64? in
                if case .followUp(let sent) = one.message.content { sent - one.heard.arrival } else { nil }
            }
            let seconds = answer[34..<40].reduce(Int64(0)) { $0 << 8 | Int64($1) }
            let rest = answer[40..<44].reduce(Int64(0)) { $0 << 8 | Int64($1) }
            let off = Double(seconds * FrameTime.second + rest - asked - (sent.last ?? 0)) / 1e6
            #expect(abs(off) < 0.5, "\(off) ms")
        }

        @Test("The port is taken, and then free again") func portTaken() async {
            let holder = socket(AF_INET, SOCK_DGRAM, 0)
            var place = Loopback.socketAddress(INADDR_ANY, ports[1])
            #expect(withUnsafePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            })
            let leader = LoopbackLeader.new(1, ports, networks: ["home"])
            defer { clocks.stop(); leader.stop() }
            leader.start()
            #expect(await until { leader.status == .problem(.portTaken) })
            close(holder)
            #expect(await until { leader.status == .leading(name(1)) })
        }

        /// Nothing is started here.
        @Test func usualValues() {
            let usual = NetworkClockLeader.Setup(interface: "en99")
            #expect(usual.ports == [319, 320] && IPv4.text(usual.group) == "224.0.1.129" && usual.domain == 0)
            #expect(usual.reach == 1 && usual.dscp == 46 && usual.listenFor == 12 * FrameTime.second)
            #expect(usual.introduceFor >= 2 * FrameTime.second && usual.listenLonger > 0)
            #expect(usual.look("en99") == nil && usual.slept() >= 0 && usual.identity == nil)
            let hardware = MACAddress([0, 0, 0x5E, 0, 0x53, 1])!
            #expect(NetworkClockLeader.identity(hardware) == 0x0000_5EFF_FE00_5301)
            let day = usual.timeOfDay() / FrameTime.second
            #expect((1_750_000_000...5_000_000_000).contains(day))
        }

        /// Without showing anything about the network of whoever runs the tests.
        @Test func recognisesNetworks() {
            func id(_ router: String, _ address: String, _ mask: String = "255.255.255.0") -> String {
                NetworkMark.id(router: router, address: address, mask: mask)
            }
            let home = id("00-00-5E-00-53-01", "192.0.2.1")
            #expect(home == id("00-00-5e-00-53-01", "192.0.2.1") && home.utf8.count == 16)
            #expect(home != id("00-00-5E-00-53-02", "192.0.2.1"))
            #expect(home != id("00-00-5E-00-53-01", "192.0.2.2"))
            #expect(home != id("00-00-5E-00-53-01", "192.0.2.1", "255.255.0.0") && !home.contains("192"))
            #expect(NetworkMark.now("en99").id == nil && NetworkMark.now(Loopback.interface).id == nil)
        }

        /// Without any network clock our own streams run like the card, and still say that they have a clock
        /// of their own.
        @Test("Sends at the pace of a sound card, as long as there is no network clock")
        func paceOfACard() async throws {
            let (port, pace) = (Loopback.freePort(), PretendedPace())
            let group = Loopback.audioGroup(1)
            pace.set(400e-6)
            let speaker = Speaker { $0.pace = pace }
            let here = Eavesdropper(group, port)
            defer { clocks.stop(); speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(group, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            // It changes its speed by 100 millionths per second.
            await pause(5)
            here.forget()
            await pause(10)
            let all = here.all
            let (first, last) = (try #require(all.first), try #require(all.last))
            let frames = last.packet!.timestamp &- first.packet!.timestamp
            let took = Double(last.arrival - first.arrival) / 1e9
            let millionths = (Double(frames) / 48_000 / took - 1) * 1e6
            #expect(abs(millionths - 400) < 60, "\(millionths)")
            #expect(speaker.sender.status[7]?.pace == .own)
        }

        // MARK: All together

        /// A computer that leads and sends, and another one that follows and listens. In the end the clock
        /// runs at the speed of a sound card.
        @Test("Sender, leader and a second listener in the same time") func allTogether() async throws {
            let port = Loopback.freePort()
            let (group, pace) = (Loopback.audioGroup(1), PretendedPace())
            let (clock, second) = (clocks.follower(), clocks.follower())
            let leader = LoopbackLeader.new(1, ports, networks: ["home"]) { $0.pace = pace }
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

            /// How many milliseconds the second listener is beside the time that the leader gives.
            func beside() -> Double? {
                guard let last = ear.all(from: 1).last(where: {
                    if case .followUp = $0.message.content { true } else { false }
                }), case .followUp(let sent) = last.message.content,
                      let reading = second.reading(at: HostClock.now), reading.isFresh
                else { return nil }
                let (frame, since) = FrameTime.frame(at: sent)
                return (reading.clock.time(of: frame) + since - Double(last.heard.arrival)) / 1e6
            }
            /// Forty times, the smallest first. Each time it is compared with a single message, and that may
            /// have been late itself if this computer was busy. So the middle says how good the listener is.
            /// It is below zero, because no message comes before its time.
            func measure() async -> [Double] {
                var all: [Double] = []
                for _ in 0..<40 {
                    await pause(0.05)
                    all.append(beside() ?? 99)
                }
                return all.sorted()
            }
            func middle(_ all: [Double]) -> Double { (all[19] + all[20]) / 2 }
            await pause(8)
            let before = await measure()
            // Now it follows a sound card. All of them go along, and nobody hears anything.
            here.forget()
            pace.set(-17.6e-6)
            await pause(150)
            let after = await measure()
            let speed = try #require(second.reading(at: HostClock.now)).clock.frameDuration
            let ppm = (ClockEstimator.Clock.nominal / speed - 1) * 1e6
            print("""
                A second listener follows the leader over the loopback: \(middle(before).text(3)) ms beside \
                it, \(before[0].text(3)) to \(before[39].text(3)); after the pace has changed \
                \(middle(after).text(3)) ms, \(after[0].text(3)) to \(after[39].text(3)), and it reads \
                \(ppm.text(2)) ppm
                """)
            for all in [before, after] {
                #expect((-0.2...0.05).contains(middle(all)) && all.count { abs($0) < 0.5 } >= 30, "\(all)")
            }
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
