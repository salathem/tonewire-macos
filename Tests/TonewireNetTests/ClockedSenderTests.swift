// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireAudio
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

private typealias Device = LoopbackClocks.Device

/// The first channel, as it went over the network.
private func left(_ heard: some Sequence<Eavesdropper.Heard>, of channels: Int = 2) -> [Int32] {
    channel(0, of: channels, heard.flatMap { $0.samples() })
}

/// How far the timestamps go on from one packet to the next, and the number of the second one, if it is not
/// by one packet.
private func gaps(_ all: [Eavesdropper.Heard]) -> [(place: Int, frames: UInt32)] {
    all.indices.dropFirst().map { ($0, all[$0].packet!.timestamp &- all[$0 - 1].packet!.timestamp) }
        .filter { $0.frames != 48 }
}

/// Where the timestamps are suddenly those of another time. If only a few packets were left out, this
/// computer was too busy for a moment.
private func jumps(_ all: [Eavesdropper.Heard]) -> [Int] {
    gaps(all).filter { $0.frames > 24_000 }.map(\.place)
}

/// Nothing at all has happened to a constant sound. If this computer was too busy, there is a fade.
private func isUndisturbed(_ all: [Eavesdropper.Heard]) -> Bool {
    jumps(all).isEmpty && (left(all).allSatisfy { $0 == 3_355_443 }
        || !gaps(all).isEmpty && largestStep(left(all)) <= fadingStep(0.4))
}

private func middle(_ values: [Double]) -> Double {
    values.isEmpty ? .nan : values.sorted()[values.count / 2]
}

extension LoopbackTests {
    /// SPEC sections 1, 4 and 7: sending in the time of a network clock, and going on by itself, whatever
    /// happens.
    @Suite struct ClockedSenderTests {
        private let port = Loopback.freePort()
        private let one = Loopback.audioGroup(1)
        private let two = Loopback.audioGroup(2)
        private let announcements = IPv4.text(SendTarget.announcementGroup)
        private let today: Int64 = 1_798_761_600 * FrameTime.second

        private func pace(_ speaker: Speaker) -> SendingPace? { speaker.sender.status[7]?.pace }

        /// Which clock the last announcement names.
        private func named(_ told: Eavesdropper) -> String? {
            let text = String(decoding: told.all.last?.bytes ?? [], as: UTF8.self)
            let lines = text.split(whereSeparator: \.isNewline)
            guard let clock = lines.first(where: { $0.hasPrefix("a=ts-refclk:") })?.dropFirst(12)
            else { return nil }
            let media = clock.hasPrefix("ptp=") ? "a=mediaclk:direct=0" : "a=mediaclk:sender"
            #expect(lines.contains(media[...]))
            return String(clock)
        }

        @Test("The clock comes, goes, comes back and starts again, and nobody hears a click")
        func comesAndGoes() async throws {
            let clocks = LoopbackClocks([Device(1, ahead: today, isOn: false)])
            clocks.change(0) { $0.ppm = 60 }
            let clock = clocks.follower()
            let speaker = Speaker { $0.clock = clock }
            let here = Eavesdropper(one, port)
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { clocks.stop(); clock.stop(); speaker.sender.stop(); here.stop(); told.stop() }
            let ours = "localmac=00-00-5E-00-53-01"
            clock.start()
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(pace(speaker) == .own)
            #expect(await until { speaker.state() == .sending && here.count > 500 })
            #expect(pace(speaker) == .own && named(told) == ours)

            // The clock comes.
            clocks.change(0) { $0.isOn = true }
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
            let since = HostClock.now
            #expect(named(told) == ours)
            #expect(await until { named(told) == clocks.name(0).name })
            let waited = Double(HostClock.now - since) / 1e9
            #expect((1.8...2.6).contains(waited), "\(waited) s")
            #expect(speaker.sender.status[7]?.announcement?.clock == .following(clocks.name(0)))
            here.forget()
            await pause(1)
            let late = here.all.compactMap { clocks.lateness($0) }
            print("""
                In the time of the clock: packets came \(late.min()!.text(3)) ms after their time at least, \
                \(middle(late).text(3)) ms in the middle
                """)
            #expect(late.count > 900 && late.min()! > -0.1 && middle(late) < 0.5)

            // It goes. The speed stays, and the name too, because it is often back at once.
            let count = told.count
            clocks.change(0) { $0.isOn = false }
            #expect(await until(3) { pace(speaker) == .networkLost(clocks.name(0)) })
            let gone = HostClock.now
            await pause(6)
            #expect(speaker.state() == .sending && named(told) == clocks.name(0).name)
            #expect(told.count <= count + 1)
            here.forget()
            await pause(0.5)
            #expect(middle(here.all.compactMap { clocks.lateness($0) }) < 0.6)
            #expect(await until(6) { named(told) == ours })
            let kept = Double(HostClock.now - gone) / 1e9
            #expect((9.5...10.6).contains(kept), "\(kept) s")
            #expect(pace(speaker) == .networkLost(clocks.name(0)))

            // It comes back, and nothing at all happens to the sound or the timestamps.
            here.forget()
            clocks.change(0) { $0.isOn = true }
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
            #expect(await until { named(told) == clocks.name(0).name })
            let back = here.all
            #expect(isUndisturbed(back) && back.count > 1500)

            // It starts again, and counts from there. One jump of the timestamps, between two fades.
            here.forget()
            clocks.change(0) { $0.ahead = -HostClock.now }
            #expect(await until(3) { jumps(here.all).count == 1 })
            await pause(1)
            let all = here.all
            let place = try #require(jumps(all).first)
            #expect(jumps(all).count == 1 && largestStep(left(all)) <= fadingStep(0.4))
            #expect(left(all[(place - 1)...place]).contains(0) && left(all.suffix(1)).last == 3_355_443)
            // The numbers of the packets go on, and the time between two of them too.
            #expect(all[place].packet!.sequenceNumber == all[place - 1].packet!.sequenceNumber &+ 1)
            let after = all.suffix(500).compactMap { clocks.lateness($0) }
            #expect(after.min()! > -0.1 && middle(after) < 0.5, "\(after.min()!) \(middle(after))")
            #expect(pace(speaker) == .network(clocks.name(0)))

            // Whoever stops the clock itself does not disturb anybody either.
            here.forget()
            clock.stop()
            #expect(await until(1) { pace(speaker) == .networkLost(clocks.name(0)) })
            await pause(0.5)
            #expect(isUndisturbed(here.all))
        }

        @Test("Another clock takes over: one jump, no click, and the new name")
        func anotherClock() async throws {
            var good = Device(2, ahead: today)
            good.clock.grandmaster.priority1 = 10
            let clocks = LoopbackClocks([good, Device(1, ahead: 500 * FrameTime.second)])
            let clock = clocks.follower()
            clock.start()
            #expect(await until { clock.status == .following(clocks.name(0)) })
            // The clock is known before the first packet. Then nothing has to jump at all.
            let speaker = Speaker { $0.clock = clock }
            let here = Eavesdropper(one, port)
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { clocks.stop(); clock.stop(); speaker.sender.stop(); here.stop(); told.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { here.count > 1000 && named(told) == clocks.name(0).name })
            #expect(jumps(here.all).isEmpty && here.all.compactMap { clocks.lateness($0) }.min()! > -0.1)
            #expect(middle(here.all.prefix(20).compactMap { clocks.lateness($0) }) < 0.6)
            clocks.change(0) { $0.isOn = false }
            #expect(await until { pace(speaker) == .network(clocks.name(1)) })
            // A wrong name would be worse than none, so this one does not wait.
            #expect(await until(1) { named(told) == clocks.name(1).name })
            await pause(0.5)
            #expect(jumps(here.all).count == 1 && largestStep([0] + left(here.all)) <= fadingStep(0.4))
            #expect(middle(here.all.suffix(300).compactMap { clocks.lateness($0, 1) }) < 0.6)
            // The better one is back.
            clocks.change(0) { $0.isOn = true }
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
            #expect(await until(1) { named(told) == clocks.name(0).name })
            #expect(jumps(here.all).count == 2 && largestStep([0] + left(here.all)) <= fadingStep(0.4))
        }

        // MARK: Nobody sits in front of it

        /// First the adapter is missing, then it has some address, then the right one, and only then the
        /// clock is switched on. After that it starts again, and the cable is out for a moment. Nobody
        /// touches the sender.
        @Test("The computer starts before the console") func startsBeforeTheConsole() async throws {
            let clocks = LoopbackClocks([Device(1, ahead: today, isOn: false)])
            let (pretence, cable) = (SendPretence(), Pretence())
            let clock = clocks.follower(look: cable.look)
            let speaker = Speaker(pretence) { $0.clock = clock }
            let here = Eavesdropper(one, port)
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { clocks.stop(); clock.stop(); speaker.sender.stop(); here.stop(); told.stop() }
            pretence.unplugAdapter()
            cable.unplugAdapter()
            clock.start()
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            await pause(1)
            #expect(speaker.state() == .problem(.noInterface) && clock.status == .problem(.noInterface))
            #expect(here.count == 0)
            cable.plugIn()
            pretence.plugIn(address("198.51.100.7"))
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            #expect(pace(speaker) == .own)
            pretence.plugIn(address("192.0.2.7"))
            #expect(await until {
                readAnnouncement(told.all.last?.bytes ?? [])?.source == address("192.0.2.7")
                    && speaker.state() == .sending
            })
            #expect(named(told)?.hasPrefix("localmac=") == true)

            clocks.change(0) { $0.isOn = true }
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
            #expect(await until { named(told) == clocks.name(0).name })
            clocks.change(0) { $0.isOn = false }
            #expect(await until { pace(speaker) == .networkLost(clocks.name(0)) })
            #expect(speaker.state() == .sending)
            clocks.change(0) { ($0.isOn, $0.ahead) = (true, 77 * FrameTime.second - HostClock.now) }
            #expect(await until { pace(speaker) == .network(clocks.name(0)) && speaker.state() == .sending })
            await pause(0.5)
            // Since it has the right address, nothing has clicked any more.
            let ssrc = try #require(here.all.last?.packet).ssrc
            let all = here.all.filter { $0.packet?.ssrc == ssrc }
            #expect(all.count > 3000 && largestStep([0] + left(all)) <= fadingStep(0.4))
            #expect(jumps(all).count == 2, "\(gaps(all))")
            #expect(middle(all.suffix(300).compactMap { clocks.lateness($0) }) < 0.6)

            // The cable is out for two seconds. After that the very first packet has the right time again.
            pretence.unplugCable()
            cable.unplugCable()
            #expect(await until { speaker.state() == .problem(.noAddress) })
            await pause(2)
            let before = here.count
            pretence.plugIn(address("192.0.2.7"))
            cable.plugIn()
            #expect(await until { speaker.state() == .sending && here.count > before + 500 })
            let after = Array(here.all.dropFirst(before))
            #expect(largestStep([0] + left(after)) <= fadingStep(0.4) && jumps(after).isEmpty)
            #expect(middle(after.compactMap { clocks.lateness($0) }) < 0.6)
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
        }

        /// While the cable is out, the clock goes. When the cable is back, the sender still runs in the time
        /// of that clock, and says so.
        @Test func theClockGoesWhileTheCableIsOut() async {
            let clocks = LoopbackClocks([Device(1, ahead: today)])
            let clock = clocks.follower()
            let speaker = Speaker { $0.clock = clock }
            defer { clocks.stop(); clock.stop(); speaker.sender.stop() }
            clock.start()
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { pace(speaker) == .network(clocks.name(0)) })
            speaker.pretence.unplugCable()
            #expect(await until { speaker.state() == .problem(.noAddress) && pace(speaker) == .own })
            clock.stop()
            speaker.pretence.plugIn()
            #expect(await until { speaker.state() == .sending })
            #expect(await until(1) { pace(speaker) == .networkLost(clocks.name(0)) })
        }

        /// It listens again and again, sends nothing while it does, and begins as soon as the address is
        /// free.
        @Test("Section 3: taken, until the other one has gone")
        func takenUntilTheOtherOneHasGone() async throws {
            let speaker = Speaker { $0.listenAgainAfter = FrameTime.second / 2 }
            let stranger = LoopbackTalkers(port: port, [one: TestTalker(channels: 2, ssrc: 5)])
            let here = Eavesdropper(one, port)
            defer { stranger.stop(); speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .taken(by: Loopback.address) })
            // As long as the other one sends, nothing changes, not even in the status.
            for _ in 0..<60 {
                await pause(0.05)
                let state = speaker.state()
                guard state == .taken(by: Loopback.address) else {
                    Issue.record("\(String(describing: state))")
                    break
                }
            }
            #expect(here.all.allSatisfy { $0.packet?.ssrc == 5 })
            stranger.stop()
            #expect(await until(3) { speaker.state() == .sending })
            #expect(await until { here.all.contains { $0.packet?.ssrc != 5 } })
            let all = here.all
            let last = try #require(all.last { $0.packet?.ssrc == 5 })
            let first = try #require(all.first { $0.packet?.ssrc != 5 })
            #expect(first.arrival - last.arrival >= 400_000_000)
        }

        /// The same if somebody only announces the address. And whoever is plugged into another network does
        /// not have to wait: nobody knows whether it is taken there.
        @Test("Section 3: taken by an announcement, and in another network") func takenElsewhere() async {
            let speaker = Speaker { $0.listenAgainAfter = FrameTime.second }
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource())
            func announce() {
                LoopbackPost().target(announcements, speaker.announcementPort)
                    .send(Sample.sap(Sample.sdp.with("239.69.10.1", one)))
            }
            await pause(0.2)
            announce()
            #expect(await until { speaker.state() == .taken(by: address("192.0.2.1")) })
            for _ in 0..<20 {
                await pause(0.1)
                announce()
            }
            #expect(speaker.state() == .taken(by: address("192.0.2.1")) && here.count == 0)
            #expect(await until(3) { speaker.state() == .sending })

            let slow = Speaker()
            defer { slow.sender.stop() }
            slow.sender.begin(.test(one, port, id: 9), from: TestSource())
            #expect(await until { slow.state(9) == .taken(by: Loopback.address) })
            speaker.sender.stop()
            await pause(1)
            #expect(slow.state(9) == .taken(by: Loopback.address))
            slow.pretence.plugIn(address("192.0.2.7"))
            #expect(await until(2) { slow.state(9) == .sending })
        }

        /// Ended while it only listens again: it is gone at once, and never begins.
        @Test func endedWhileTaken() async {
            let speaker = Speaker { $0.listenAgainAfter = 0 }
            let stranger = LoopbackTalkers(port: port, [one: TestTalker(channels: 2, ssrc: 5)])
            let here = Eavesdropper(one, port)
            defer { stranger.stop(); speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { speaker.state() == .taken(by: Loopback.address) })
            speaker.sender.end(7)
            #expect(speaker.sender.status.isEmpty)
            stranger.stop()
            await pause(1)
            #expect(here.all.allSatisfy { $0.packet?.ssrc == 5 })
        }

        // MARK: The real-time thread

        @Test("Architecture: following a clock allocates no memory") func neverAllocates() async {
            let clocks = LoopbackClocks([
                Device(1, ahead: today, isOn: false), Device(2, ahead: 0, isOn: false),
            ])
            let clock = clocks.follower()
            let (speaker, source) = (Speaker { $0.clock = clock }, TestSource())
            defer { clocks.stop(); clock.stop(); speaker.sender.stop() }
            clock.start()
            speaker.sender.begin(.test(one, port, channels: 8), from: source)
            #expect(await until { speaker.state() == .sending && source.count > 100 })
            let begin = source.count
            var seen: Set<String> = []
            func note(_ name: String, _ isTrue: () -> Bool) async {
                if await until(6, isTrue) { seen.insert(name) }
            }
            let allocations = await AllocationCounter.count(on: source.thread.load(ordering: .relaxed)) {
                clocks.change(0) { $0.isOn = true }
                await note("comes") { pace(speaker) == .network(clocks.name(0)) }
                clocks.change(0) { $0.ahead += 1000 * FrameTime.second }
                await pause(2)
                clocks.change(0) { $0.isOn = false }
                await note("stops") { pace(speaker) == .networkLost(clocks.name(0)) }
                clocks.change(1) { $0.isOn = true }
                await note("another one") { pace(speaker) == .network(clocks.name(1)) }
                speaker.pretence.unplugCable()
                await note("unplugged") { speaker.state() == .problem(.noAddress) }
                speaker.pretence.plugIn()
                await note("back") { pace(speaker) == .network(clocks.name(1)) }
                clock.stop()
                await note("stopped") { pace(speaker) == .networkLost(clocks.name(1)) }
            }
            #expect(allocations == 0 && source.count > begin + 3000)
            #expect(seen == ["comes", "stops", "another one", "unplugged", "back", "stopped"])
        }
    }
}
