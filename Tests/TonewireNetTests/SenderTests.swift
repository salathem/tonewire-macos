// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// The largest step in a constant sound that fades in or out within 5 ms.
func fadingStep(_ level: Double) -> Int32 { Int32(level * 8_388_608 * 1.5 / 240 * 1.01) + 1 }

func largestStep(_ samples: [Int32]) -> Int32 {
    zip(samples, samples.dropFirst()).reduce(0) { max($0, abs($1.0 - $1.1)) }
}

/// Every channel for itself.
func channel(_ number: Int, of channels: Int, _ samples: [Int32]) -> [Int32] {
    stride(from: number, to: samples.count, by: channels).map { samples[$0] }
}

/// What came since the computer was last stuck for so long that packets were left out.
private func unbroken(_ all: [Eavesdropper.Heard]) -> ArraySlice<Eavesdropper.Heard> {
    let stamps = all.map { $0.packet?.timestamp ?? 0 }
    let begin = stamps.indices.dropFirst().last { stamps[$0] != stamps[$0 - 1] &+ 48 } ?? 0
    return all[begin...]
}

/// The parts of the `o=` line: name, session number, version, and the address at the end. Without the numbers
/// in front of the description: one of them is random, and may look like a space.
private func origin(_ announcement: [UInt8]) -> [String] {
    String(decoding: announcement.dropFirst(8), as: UTF8.self).split(whereSeparator: \.isNewline)
        .first { $0.contains("o=") }.map { $0.split(separator: " ").map(String.init) } ?? []
}

private func version(_ announcement: [UInt8]) -> UInt64 { UInt64(origin(announcement)[2])! }
private func isDeletion(_ announcement: [UInt8]) -> Bool { announcement[0] == 0x24 }

extension LoopbackTests {
    /// SPEC sections 2, 3, 4 and 6: sending. Everything over the loopback interface, and announced on another
    /// port than usual.
    @Suite struct SenderTests {
        private let port = Loopback.freePort()
        private let one = Loopback.audioGroup(1)
        private let two = Loopback.audioGroup(2)
        private let announcements = IPv4.text(SendTarget.announcementGroup)

        // MARK: Packets

        @Test("Section 3: sends only what was ordered, and only after listening") func sendsOnlyWhatWasOrdered()
            async throws {
            let (speaker, source) = (Speaker(), TestSource(constant: 0.4))
            let here = Eavesdropper(one, port)
            let otherPort = Eavesdropper(one, port == 65_535 ? port - 1 : port + 1)
            let otherGroup = Eavesdropper(two, port)
            defer { speaker.sender.stop(); here.stop(); otherPort.stop(); otherGroup.stop() }
            #expect(speaker.sender.status.isEmpty)
            let begin = HostClock.now
            #expect(speaker.sender.begin(.test(one, port), from: source))
            #expect(speaker.state() == .listening)
            #expect(await until { speaker.state() == .sending && here.count > 0 })
            await pause(1)
            speaker.sender.end(7)
            #expect(await until { speaker.sender.status.isEmpty })
            await pause(0.1)
            let after = here.count
            await pause(0.5)
            #expect(here.count == after && otherPort.count == 0 && otherGroup.count == 0)
            let all = here.all
            let first = try #require(all.first?.packet)
            // Nothing before it has listened long enough.
            #expect(all[0].arrival - begin >= 400_000_000 && all.count > 900)
            #expect(all.allSatisfy { heard in
                heard.reach == 0 && heard.typeOfService == 34 << 2 && heard.bytes.count == 12 + 288
                    && heard.bytes[0] == 0x80 && heard.packet?.payloadType == 98 && heard.packet?.ssrc == first.ssrc
            })
            #expect(first.ssrc & 0xFFFF_FF00 == OwnAnnouncement.ssrcBase(for: 7))
            let packets = all.compactMap(\.packet)
            #expect(zip(packets, packets.dropFirst()).allSatisfy {
                $1.sequenceNumber == $0.sequenceNumber &+ 1 && $1.timestamp == $0.timestamp &+ 48
            })
            // It begins and ends with a fade, and in between it is as loud as the source.
            let left = channel(0, of: 2, all.flatMap { $0.samples() })
            #expect(largestStep([0] + left + [0]) <= fadingStep(0.4))
            #expect(left.max() == 3_355_443 && left.count { $0 == 3_355_443 } > 40_000)
            // A block was asked for when its last frame was over.
            let times = source.blockTimes
            #expect(zip(times, times.dropFirst()).allSatisfy { abs($1 - $0 - FrameTime.millisecond) < 2 })
            #expect(all[0].arrival - times[0] >= FrameTime.millisecond)
        }

        /// Case 7, from the other side. Every channel has a sound of its own, so an exchange would show.
        @Test("Section 2, case 7: L24 and L16, 1 to 8 channels, each packet in one piece",
              arguments: [SampleFormat.l24, .l16])
        func allFormats(format: SampleFormat) async throws {
            let speaker = Speaker()
            let (sound, bytesEach) = format == .l24 ? (numbers(), 3) : (numbers16, 2)
            let ears = (1...8).map { Eavesdropper(Loopback.audioGroup(10 + $0), port) }
            defer { speaker.sender.stop(); ears.forEach { $0.stop() } }
            for channels in 1...8 {
                let stream = OwnStream.test(
                    Loopback.audioGroup(10 + channels), port, id: UInt64(channels), format: format,
                    channels: channels)
                #expect(speaker.sender.begin(stream, from: TestSource(sound)))
            }
            #expect(await until { ears.allSatisfy { unbroken($0.all).count > 200 } })
            for channels in 1...8 {
                #expect(ears[channels - 1].all.allSatisfy { $0.bytes.count == 12 + 48 * bytesEach * channels })
                // After the fade every single sample is exactly what the source gave.
                let samples = unbroken(ears[channels - 1].all).dropFirst(10).flatMap { $0.samples(bytesEach) }
                let frames = (0..<channels).map { number in
                    channel(number, of: channels, samples).map { sample in
                        format == .l24 ? frame(in: Float(sample) / 8_388_608, channel: number)
                            : frame16(in: Float(sample) / 32_768, channel: number)
                    }
                }
                #expect(frames.allSatisfy { $0 == frames[0] })
                #expect(isUnbroken(frames[0], startsAgainAfter: format == .l24 ? 1 << 18 : 1 << 12))
            }
        }

        /// What a source must not do. None of it may become noise.
        @Test("Section 9: no number is silence, too loud stays at the limit") func rubbishFromTheSource() async {
            let speaker = Speaker()
            let values: [Float] = [.nan, .infinity, -.infinity, 5, -5, 1, -1, 0.25]
            let (l24, l16) = (Eavesdropper(one, port), Eavesdropper(two, port))
            defer { speaker.sender.stop(); l24.stop(); l16.stop() }
            for (id, format) in [(1, .l24), (2, .l16)] as [(UInt64, SampleFormat)] {
                speaker.sender.begin(
                    .test(id == 1 ? one : two, port, id: id, format: format, channels: 8),
                    from: TestSource { channel, _ in values[channel] })
            }
            #expect(await until { l24.count > 50 && l16.count > 50 })
            let (top, bottom) = (Int32(8_388_607), Int32(-8_388_608))
            #expect(l24.all.last?.samples().prefix(8) == [0, 0, 0, top, bottom, top, bottom, 2_097_152])
            #expect(l16.all.last?.samples(2).prefix(8) == [0, 0, 0, 32_767, -32_768, 32_767, -32_768, 8192])
        }

        @Test("Nothing from the source is silence, not nothing, and after that comes a fade")
        func nothingFromTheSource() async {
            let (speaker, source, here) = (Speaker(), TestSource(constant: 0.4), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: source)
            #expect(await until { here.count > 100 })
            here.forget()
            source.isEmpty.store(true, ordering: .relaxed)
            await pause(0.3)
            // The rubbish that the source leaves behind does not go out, not even at the beginning.
            let silent = here.all
            #expect(silent.count > 200 && silent.allSatisfy { $0.samples().allSatisfy { $0 >= 0 } })
            #expect(silent.suffix(150).allSatisfy { $0.samples().allSatisfy { $0 == 0 } })
            #expect(speaker.state() == .sending)
            here.forget()
            source.isEmpty.store(false, ordering: .relaxed)
            #expect(await until { here.count > 200 })
            let left = channel(0, of: 2, here.all.flatMap { $0.samples() })
            #expect(largestStep([0] + left) <= fadingStep(0.4) && left.last == 3_355_443)
        }

        // MARK: Where it may send

        @Test("Section 3: the socket refuses") func theSocketRefuses() async throws {
            let interface = if_nametoindex(Loopback.interface)
            let forbidden = Loopback.group(5)
            let ear = Eavesdropper(forbidden, port)
            defer { ear.stop() }
            // Such a target cannot even be made. If it exists all the same, nothing goes out.
            #expect(SendTarget(group: address(forbidden), port: port, reserved: nil) == nil)
            #expect(SendTarget(group: Loopback.address, port: port, reserved: nil) == nil)
            #expect(SendTarget(group: address(one), port: port, reserved: reservedGroups) != nil)
            #expect(SendTarget(group: address("239.254.0.7"), port: port, reserved: reservedGroups) == nil)
            let bad = try LoopbackSender.open(SendTarget(unchecked: address(forbidden), port: port), on: interface)
            defer { bad.close() }
            #expect([1, 2, 3].withUnsafeBytes { bad.transmit($0) } == EPERM)
            await pause(0.3)
            #expect(ear.count == 0)
            // Without an interface, and with an address that this computer does not have.
            let good = try #require(SendTarget(group: address(one), port: port, reserved: reservedGroups))
            #expect(throws: GroupSocket.Failure.self) { try LoopbackSender.open(good, on: 0) }
            #expect(throws: GroupSocket.Failure.self) {
                try LoopbackSender.look(at: good, from: address("192.0.2.77"))
            }
        }

        /// What the package itself opens, without the limit of the tests. Nothing is sent here.
        @Test("Section 3: the reach comes from the target, and the urgency can be changed")
        func reachAndUrgency() throws {
            let interface = Int32(if_nametoindex(Loopback.interface))
            for reach in [1, 7, 255] as [UInt8] {
                let target = try #require(
                    SendTarget(group: address(one), port: port, reserved: reservedGroups, timeToLive: reach))
                let found = try LoopbackSender.look(at: target)
                #expect(found.interface == interface && found.reach == reach && found.typeOfService == 34 << 2)
                #expect(try LoopbackSender.look(at: target, dscp: 46).typeOfService == 46 << 2)
                #expect(try LoopbackSender.look(at: target, dscp: 200).typeOfService == 0)
            }
            #expect(try LoopbackSender.look(at: SendTarget(announcementsTo: port)).reach == 255)
            // What a stream asks for is what its target says, and so is what its description says.
            let stream = OwnStream(
                id: 1, name: "", group: one, reserved: nil, format: .l24, channels: 2, timeToLive: 9)
            #expect(stream?.target?.timeToLive == 9 && stream?.target?.port == 5004)
        }

        @Test("What is usual, and what we cannot send") func usualValues() {
            let usual = Transmission.Setup(interface: "en99", permit: SendPermit())
            #expect(usual.listenFor >= 10 * FrameTime.second && usual.announcementPort == 9875 && usual.dscp == 34)
            #expect(usual.listenFor == 12 * FrameTime.second && usual.listenAgainAfter == 30 * FrameTime.second)
            #expect(usual.namesClockAfter == 2 * FrameTime.second && usual.clock == nil)
            #expect(usual.namesLostClockFor == 10 * FrameTime.second)
            #expect(usual.look("en99") == nil && usual.showsHardwareAddress)
            // Seconds since 1900: this is somewhere between 2026 and 2090.
            #expect((3_976_000_000...6_000_000_000).contains(usual.secondsSince1900()))
            #expect((1...100).allSatisfy { _ in abs(usual.pause(1, 300) - 10 * FrameTime.second) <= 3_333_333_333 })
            func new(_ format: SampleFormat, _ channels: Int) -> OwnStream? {
                OwnStream(id: 1, name: "", group: one, reserved: nil, format: format, channels: channels)
            }
            #expect(new(.l24, 0) == nil && new(.l16, 9) == nil && new(.other("L20"), 2) == nil)
            #expect(new(.l24, 8)?.target?.timeToLive == 1)
        }

        // MARK: Is somebody else there?

        @Test("Sections 3 and 4, case 16: not allowed, taken, and announced by somebody else")
        func notAllowedAndTaken() async {
            let speaker = Speaker(listenFor: 1)
            let talkers = LoopbackTalkers(port: port, [two: TestTalker(channels: 2, ssrc: 5)])
            let (here, there) = (Eavesdropper(one, port), Eavesdropper(two, port))
            defer { speaker.sender.stop(); talkers.stop(); here.stop(); there.stop() }
            speaker.sender.begin(.test("239.254.0.140", port, id: 1), from: TestSource())
            speaker.sender.begin(.test("224.0.1.129", port, id: 2), from: TestSource())
            speaker.sender.begin(.test(two, port, id: 3), from: TestSource())
            #expect(await until {
                speaker.state(1) == .targetNotAllowed && speaker.state(2) == .targetNotAllowed
                    && speaker.state(3) == .taken(by: Loopback.address)
            })
            // What has ended gives up its place.
            for id in 20..<30 as Range<UInt64> {
                #expect(speaker.sender.begin(.test("239.254.0.1", port, id: id), from: TestSource()))
                #expect(speaker.state(id) == .targetNotAllowed)
                speaker.sender.end(id)
                #expect(speaker.state(id) == nil)
            }
            // Nobody sends here, but somebody announces the address, even with another port.
            speaker.sender.begin(.test(one, port, id: 5), from: TestSource())
            await pause(0.4)
            #expect(speaker.state(5) == .listening)
            LoopbackPost().target(announcements, speaker.announcementPort)
                .send(Sample.sap(Sample.sdp.with("239.69.10.1", one)))
            #expect(await until { speaker.state(5) == .taken(by: address("192.0.2.1")) })
            await pause(1.2)
            #expect(speaker.state(5) == .taken(by: address("192.0.2.1")) && here.count == 0)
            #expect(speaker.state(3) == .taken(by: Loopback.address))
            #expect(there.all.allSatisfy { $0.packet?.ssrc == 5 })
            // The other one stops. By itself it only listens again after half a minute, but who begins anew
            // does not have to wait for that.
            talkers.stop()
            await pause(1.5)
            #expect(speaker.state(3) == .taken(by: Loopback.address))
            speaker.sender.begin(.test(two, port, id: 3), from: TestSource())
            #expect(await until { speaker.state(3) == .sending })
        }

        /// It may still be fading out, or run in another part of the same program.
        @Test("Section 3: our own stream is nobody else") func ourOwnStreamIsNobodyElse() async {
            let speaker = Speaker()
            let second = Speaker(announcementPort: speaker.announcementPort)
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); second.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { speaker.state() == .sending && here.count > 0 })
            speaker.sender.end(7)
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(speaker.state() == .listening)
            #expect(await until { speaker.state() == .sending })
            // It announces itself, too, while the second one listens.
            speaker.pretence.announceEvery(0.05)
            second.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { second.state() == .sending })
            // Every beginning has an SSRC of its own.
            #expect(await until { Set(here.all.compactMap(\.packet?.ssrc)).count == 3 })
            // Another stream for the same address is somebody else, even if it is ours.
            speaker.sender.begin(.test(one, port, id: 8), from: TestSource())
            #expect(await until { speaker.state(8) == .taken(by: Loopback.address) })
        }

        /// It has our address too, but it is not our stream. Nobody sends anything here.
        @Test("Section 3: another program on this computer announces the same address")
        func anotherProgramOnThisComputer() async throws {
            let speaker = Speaker(listenFor: 1)
            defer { speaker.sender.stop() }
            func announce(_ id: UInt64) throws {
                let target = try #require(SendTarget(group: address(one), port: port, reserved: nil))
                let announcement = try #require(OwnAnnouncement(
                    id: id, name: "Other", target: target, source: Loopback.address, format: .l24, channels: 2,
                    clock: .free(port: nil), version: 5))
                LoopbackPost().target(announcements, speaker.announcementPort)
                    .send(announcement.packet(deletion: false))
            }
            speaker.sender.begin(.test(one, port), from: TestSource())
            await pause(0.3)
            // Our own from a moment ago.
            try announce(7)
            await pause(0.3)
            #expect(speaker.state() == .listening)
            try announce(99)
            #expect(await until { speaker.state() == .taken(by: Loopback.address) })
        }

        /// So much arrives that it cannot read everything at once. What it has not read yet may be what matters.
        @Test("Section 3: a flood of rubbish hides nobody") func floodOfRubbish() async {
            let (speaker, here) = (Speaker(listenFor: 0.8), Eavesdropper(one, port))
            defer { speaker.pretence.letGo(); speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource())
            await pause(0.2)
            #expect(speaker.state() == .listening)
            #expect(await speaker.pretence.hold())
            let post = LoopbackPost().target(announcements, speaker.announcementPort)
            for i in 0..<1500 {
                post.send([1, 2, 3])
                if i % 50 == 0 { usleep(200) }
            }
            post.send(Sample.sap(Sample.sdp.with("239.69.10.1", one)))
            await pause(0.6)
            speaker.pretence.letGo()
            #expect(await until { speaker.state() == .taken(by: address("192.0.2.1")) })
            #expect(here.count == 0)
        }

        /// Whoever hears nothing because it cannot hear anything must not begin.
        @Test("Section 3: with a broken ear it does not begin") func brokenEar() async throws {
            let speaker = Speaker(listenFor: 1)
            let here = Eavesdropper(one, port)
            defer { speaker.sender.stop(); here.stop() }
            for group in [one, announcements] {
                speaker.sender.begin(.test(one, port), from: TestSource())
                await pause(0.3)
                #expect(speaker.state() == .listening)
                speaker.pretence.breakSocket(of: group, isEar: true)
                #expect(await until(0.6) { speaker.state() == .problem(.system(ENOTSOCK)) })
                await pause(1.2)
                #expect(speaker.state() == .problem(.system(ENOTSOCK)) && here.count == 0)
                // It tries again by itself, and listens for the whole time again.
                #expect(await until { speaker.state() == .listening })
                let since = HostClock.now
                #expect(await until { speaker.state() == .sending })
                #expect(HostClock.now - since > 800_000_000)
                speaker.sender.end(7)
                #expect(await until { speaker.sender.status.isEmpty })
                await pause(0.1)
                here.forget()
            }
        }

        /// A program that keeps exactly this address for itself. We cannot listen, so we do not send.
        @Test("Section 3: the port is taken, and then free again") func portTaken() async {
            let speaker = Speaker()
            defer { speaker.sender.stop() }
            for (group, itsPort) in [(one, port), (announcements, speaker.announcementPort)] {
                let holder = socket(AF_INET, SOCK_DGRAM, 0)
                var place = Loopback.socketAddress(address(group), itsPort)
                let works = withUnsafePointer(to: &place) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                    }
                }
                #expect(works)
                speaker.sender.begin(.test(one, port), from: TestSource())
                #expect(await until { speaker.state() == .problem(.portTaken) })
                await pause(1)
                #expect(speaker.state() == .problem(.portTaken))
                close(holder)
                #expect(await until { speaker.state() == .sending })
                #expect(speaker.pretence.isListening(to: announcements, speaker.announcementPort))
                speaker.sender.end(7)
                // Without any stream it does not listen to the announcements either.
                #expect(await until { !speaker.pretence.isListening(to: announcements, speaker.announcementPort) })
                #expect(speaker.sender.status.isEmpty)
            }
        }

        // MARK: Cable and Wi-Fi

        /// Unplugged at home and plugged in somewhere else: there nobody knows whether the address is free.
        @Test("Section 3: the same address goes on, another one listens first") func anotherNetwork() async throws {
            let (home, away, third) = (address("192.0.2.1"), address("198.51.100.1"), address("203.0.113.1"))
            let speaker = Speaker(SendPretence(home), listenFor: 0.8)
            let here = Eavesdropper(one, port)
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { speaker.sender.stop(); here.stop(); told.stop() }
            func announcers() -> Set<UInt32> {
                defer { told.forget() }
                return Set(told.all.compactMap { readAnnouncement($0.bytes)?.source })
            }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            #expect(announcers() == [home])

            // Out for a moment, with the same address: it goes on at once.
            speaker.pretence.unplugCable()
            #expect(await until { speaker.state() == .problem(.noAddress) })
            await pause(0.1)
            let before = here.all
            await pause(0.3)
            #expect(here.count == before.count)
            speaker.pretence.plugIn(home)
            #expect(await until(0.75) { speaker.state() == .sending && here.count > before.count })
            await pause(0.2)
            let after = Array(here.all.dropFirst(before.count))
            #expect(Set(here.all.compactMap(\.packet?.ssrc)).count == 1)
            // The same SSRC, so the timestamps must have gone on by the length of the pause.
            let (last, next) = (try #require(before.last), try #require(after.first))
            let frames = try #require(next.packet).timestamp &- (try #require(last.packet)).timestamp
            let passed = Double(next.arrival - last.arrival) / 1e6
            #expect(passed > 250 && abs(Double(frames) / 48 - passed) < 10, "\(frames) frames in \(passed) ms")
            // And it does not begin in the middle of the sound.
            #expect(largestStep([0] + channel(0, of: 2, after.flatMap { $0.samples() })) <= fadingStep(0.4))

            // Another address, and it has not even seen that the cable was out.
            _ = announcers()
            speaker.pretence.plugIn(away)
            #expect(await until(1) { speaker.state() == .listening })
            await pause(0.05)
            let (old, since) = (here.all, HostClock.now)
            #expect(await until(3) { speaker.state() == .sending && here.count > old.count + 300 })
            let new = Array(here.all.dropFirst(old.count))
            let ssrc = try #require(new.first?.packet).ssrc
            #expect(new[0].arrival - since > 600_000_000 && new.allSatisfy { $0.packet?.ssrc == ssrc })
            #expect(ssrc != old.last?.packet?.ssrc)
            #expect(largestStep([0] + channel(0, of: 2, new.flatMap { $0.samples() })) <= fadingStep(0.4))
            #expect(announcers() == [away])

            // In the next network somebody else has the address.
            let stranger = LoopbackTalkers(port: port, [one: TestTalker(channels: 2, ssrc: 5)])
            defer { stranger.stop() }
            speaker.pretence.plugIn(third)
            #expect(await until(2) { speaker.state() == .taken(by: Loopback.address) })
            await pause(0.05)
            here.forget()
            await pause(1)
            #expect(speaker.state() == .taken(by: Loopback.address))
            #expect(here.count > 900 && here.all.allSatisfy { $0.packet?.ssrc == 5 })
        }

        /// Ended while the cable is out: when it is back, nothing of it may come any more, not even silence.
        @Test func endedWithoutACable() async {
            let (speaker, here) = (Speaker(), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            weak var source: TestSource?
            do {
                let new = TestSource()
                source = new
                speaker.sender.begin(.test(one, port), from: new)
            }
            #expect(await until { speaker.state() == .sending && here.count > 200 })
            speaker.pretence.unplugAdapter()
            #expect(await until { speaker.state() == .problem(.noInterface) })
            #expect(source != nil)
            speaker.sender.end(7)
            // It is over right now, and nobody holds on to anything of it any more.
            #expect(await until(1) { source == nil })
            let before = here.count
            speaker.pretence.plugIn()
            await pause(1.2)
            #expect(here.count == before && speaker.sender.status.isEmpty)
        }

        @Test("Section 3: never over Wi-Fi, not even if the interface becomes Wi-Fi while it sends")
        func neverOverWiFi() async {
            let speaker = Speaker()
            let here = Eavesdropper(one, port)
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { speaker.sender.stop(); here.stop(); told.stop() }
            speaker.pretence.becomeWiFi(true)
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { speaker.state() == .problem(.wiFi) })
            await pause(1)
            #expect(speaker.state() == .problem(.wiFi) && here.count == 0 && told.count == 0)
            // Not even a socket for sending was opened.
            #expect(speaker.pretence.outletCount.load(ordering: .relaxed) == 0)
            speaker.pretence.becomeWiFi(false)
            // Nothing else about the interface has changed, so it only notices after five seconds.
            #expect(await until(7) { speaker.state() == .sending && here.count > 0 })
            // The same name now stands for another adapter. Its hardware address gives that away at once.
            speaker.pretence.becomeWiFi(true)
            speaker.pretence.plugIn(Loopback.address, MACAddress([0, 0, 0x5E, 0, 0x53, 2])!)
            #expect(await until(1) { speaker.state() == .problem(.wiFi) })
            await pause(0.1)
            here.forget()
            told.forget()
            await pause(1)
            #expect(here.count == 0 && told.count == 0)
        }

        /// Without a new adapter it takes longer, but it does not stay unnoticed.
        @Test("Section 3: becomes Wi-Fi without any other sign") func becomesWiFiSilently() async {
            let (speaker, here) = (Speaker(), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { speaker.state() == .sending })
            speaker.pretence.becomeWiFi(true)
            #expect(await until(6) { speaker.state() == .problem(.wiFi) })
            await pause(0.1)
            here.forget()
            await pause(0.5)
            #expect(here.count == 0)
        }

        /// The system answers every packet with an error. After two seconds it tries another socket.
        @Test("A socket that no longer sends is replaced") func aBrokenSocketIsReplaced() async {
            let (speaker, here) = (Speaker(), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: TestSource(constant: 0.4))
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            speaker.pretence.breakSocket(of: one, isEar: false)
            #expect(await until { speaker.state() == .problem(.system(ENOTSOCK)) })
            await pause(0.1)
            here.forget()
            await pause(0.5)
            #expect(here.count == 0)
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            #expect(largestStep([0] + channel(0, of: 2, here.all.flatMap { $0.samples() })) <= fadingStep(0.4))
        }

        @Test func problemsWhenSending() {
            #expect(NetworkProblem(sending: ENXIO) == .noInterface)
            #expect(NetworkProblem(sending: EADDRNOTAVAIL) == .noAddress)
            #expect(NetworkProblem(sending: ENETDOWN) == .noAddress)
            #expect(NetworkProblem(sending: EHOSTUNREACH) == .notPermitted(EHOSTUNREACH))
            #expect(NetworkProblem(sending: EPERM) == .notPermitted(EPERM))
            #expect(NetworkProblem(sending: EADDRINUSE) == .portTaken)
            #expect(NetworkProblem(sending: EMSGSIZE) == .system(EMSGSIZE))
        }

        // MARK: Announcing

        @Test("Section 4: can be found, and is withdrawn at the end") func isFound() async throws {
            // Nobody else is in these. See `Loopback.memberships`.
            let (one, two) = (Loopback.audioGroup(201), Loopback.audioGroup(202))
            let speaker = Speaker()
            let finder = StreamFinder(StreamFinder.Source(
                interface: Loopback.interface, port: speaker.announcementPort))
            let found = Mutex<StreamFinder.Report>(StreamFinder.Report())
            defer { speaker.sender.stop(); finder.stop() }
            finder.start { report in found.withLock { $0 = report } }
            await pause(0.3)
            speaker.sender.begin(.test(one, port, id: 1, name: "Übungsmix «Zoë» 2"), from: TestSource())
            speaker.sender.begin(
                .test(two, port, id: 2, name: "Z", format: .l16, channels: 5), from: TestSource())
            func stream(_ id: UInt64, _ name: String, _ group: String, _ format: SampleFormat, _ channels: Int)
                -> AnnouncementList.Entry {
                AnnouncementList.Entry(
                    stream: Announcement.Stream(
                        name: name, group: group, port: port, channels: channels, rate: 48_000, format: format,
                        payloadType: 98),
                    source: Loopback.address, seenRecently: true,
                    identity: Announcement.Identity(
                        session: OwnAnnouncement.session(for: id), origin: IPv4.text(Loopback.address)))
            }
            let first = stream(1, "Übungsmix «Zoë» 2", one, .l24, 2)
            let second = stream(2, "Z", two, .l16, 5)
            #expect(await until { Set(found.withLock { $0.streams.map(\.stream.name) }) == ["Z", first.stream.name] })
            #expect(found.withLock { $0.streams.contains(first) && $0.streams.contains(second) })
            // Whoever sends no longer listens there.
            #expect(await until { Loopback.memberships(one).isEmpty && Loopback.memberships(two).isEmpty })
            speaker.sender.end(1)
            #expect(await until { found.withLock { $0.streams } == [second] })
            speaker.sender.stop()
            #expect(await until { found.withLock { $0.streams.isEmpty } })
            #expect(speaker.sender.status.isEmpty)
        }

        /// A program that quits does not wait for long. Until then all of them must be withdrawn, otherwise they
        /// stay in the lists of others.
        @Test("Section 4: four streams are withdrawn in time, three times each") func fourAreWithdrawnInTime() async {
            let speaker = Speaker()
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { speaker.sender.stop(); told.stop() }
            for i in 0..<4 {
                speaker.sender.begin(
                    .test(Loopback.audioGroup(21 + i), port, id: UInt64(2 * i + 2), name: "Mix \(i)"),
                    from: TestSource())
            }
            #expect(await until { told.count == 4 })
            let there = told.all.map(\.bytes)
            told.forget()
            let end = HostClock.now
            speaker.sender.stop()
            #expect(await until(1) { told.count == 12 })
            await pause(0.2)
            let gone = told.all
            let took = Double((gone.last?.arrival ?? .max) - end) / 1e6
            print("Four streams withdrawn after \(took) ms")
            #expect(gone.count == 12 && gone.allSatisfy { isDeletion($0.bytes) } && took < 300, "\(took) ms")
            #expect(gone.allSatisfy { $0.reach == 0 } && !there.contains(where: isDeletion))
            // Everybody is there in the first round already, and names the number under which it was announced.
            #expect(Set(gone.prefix(4).map { $0.bytes[2..<8] }) == Set(there.map { $0[2..<8] }))
        }

        @Test("Section 4: our clock, by its hardware address or without") func namesOurClock() async {
            for shows in [true, false] {
                let speaker = Speaker { $0.showsHardwareAddress = shows }
                let told = Eavesdropper(announcements, speaker.announcementPort)
                defer { speaker.sender.stop(); told.stop() }
                speaker.sender.begin(.test(one, port), from: TestSource())
                #expect(await until { told.count == 1 })
                let text = String(decoding: told.all.first?.bytes ?? [], as: UTF8.self)
                #expect(text.contains(shows ? "a=ts-refclk:localmac=00-00-5E-00-53-01\r\n" : "a=ts-refclk:local\r\n"))
                #expect(text.contains("a=mediaclk:sender\r\n") && !text.contains("ptp") && !text.contains("private"))
                speaker.sender.stop()
                #expect(await until { told.count == 4 })
            }
        }

        /// Case 17, and what comes with it. The clock of the computer is only pretended.
        @Test("Section 4, case 17: same name and session, and a version that never falls back") func versions()
            async throws {
            let id = UInt64.random(in: 0 ... .max)
            let pretence = SendPretence()
            let announcementPort = Loopback.freePort()
            let told = Eavesdropper(announcements, announcementPort)
            defer { told.stop() }
            func new(lastVersion: UInt64 = 0) -> Speaker {
                let speaker = Speaker(pretence, announcementPort: announcementPort, listenFor: 0.2)
                speaker.sender.begin(.test(one, port, id: id, lastVersion: lastVersion), from: TestSource())
                return speaker
            }
            let first = new()
            #expect(await until { told.count == 1 })
            let earliest = try #require(told.all.last?.bytes)
            #expect(version(earliest) == 4_000_000_000)
            // The app can store that, and show the user the same description that went out.
            let shown = try #require(first.sender.status[id]?.announcement)
            #expect(shown.version == 4_000_000_000 && shown.packet(deletion: false) == earliest)

            // Its description changes: another adapter with the same address. The clock was turned back.
            pretence.setClock(3_000_000_000)
            pretence.plugIn(Loopback.address, MACAddress([0, 0, 0x5E, 0, 0x53, 9])!)
            #expect(await until { told.count == 2 })
            let changed = try #require(told.all.last?.bytes)
            #expect(String(decoding: changed, as: UTF8.self).contains("localmac=00-00-5E-00-53-09\r\n"))
            #expect(changed[2..<4] != earliest[2..<4] && version(changed) == 4_000_000_001)

            // Stopped, and begun again by another sender. The deletion names the last description.
            first.sender.stop()
            #expect(await until { told.count == 5 })
            let gone = told.all.suffix(3).map(\.bytes)
            #expect(gone.allSatisfy { isDeletion($0) && $0[2..<8] == changed[2..<8] })
            #expect(gone.allSatisfy { version($0) == version(changed) && origin($0).last == origin(changed).last })
            let second = new()
            #expect(await until { told.count == 6 })
            #expect(version(try #require(told.all.last?.bytes)) == 4_000_000_002)

            // Somebody has stored a higher one. And the highest of all does not crash anything.
            for (last, expected) in [(5_000_000_000, 5_000_000_001), (.max, .max)] as [(UInt64, UInt64)] {
                let before = told.count
                second.sender.begin(.test(one, port, id: id, lastVersion: last), from: TestSource())
                #expect(await until { told.count == before + 4 })
                #expect(version(try #require(told.all.last?.bytes)) == expected)
            }
            second.sender.stop()
            // Name, session and address are the same in all of them.
            #expect(Set(told.all.map { origin($0.bytes)[1] }) == ["\(id >> 1)"])
            #expect(Set(told.all.compactMap { readAnnouncement($0.bytes)?.streams.first?.name }) == ["In-ear café"])
        }

        /// It counts all announcements on the network, not only its own.
        @Test("Section 4: repeats itself, and counts the others") func repeatsItself() async {
            let speaker = Speaker()
            let told = Eavesdropper(announcements, speaker.announcementPort)
            defer { speaker.sender.stop(); told.stop() }
            speaker.pretence.announceEvery(0.05)
            speaker.sender.begin(.test(one, port), from: TestSource())
            #expect(await until { told.count >= 5 })
            #expect(Set(told.all.map(\.bytes)).count == 1 && told.all.allSatisfy { $0.reach == 0 })
            func counts() -> [Int] { speaker.pretence.counts.withLock { $0.map(\.self) } }
            #expect(Set(counts()) == [1])
            let post = LoopbackPost().target(announcements, speaker.announcementPort)
            for i in 1...30 as ClosedRange<UInt8> {
                post.send(Sample.sap(Sample.sdp.with("239.69.10.1", "239.69.10.\(i)"), hash: i))
            }
            #expect(await until { counts().last == 31 })
            // One is withdrawn.
            post.send(Sample.sap(Sample.sdp, first: 0x24, hash: 3))
            #expect(await until { counts().last == 30 })
        }

        // MARK: Coming and going

        @Test("Eight at the same time, and no more") func eightAtTheSameTime() async {
            let speaker = Speaker()
            let ears = (0..<8).map { Eavesdropper(Loopback.audioGroup(31 + $0), port) }
            defer { speaker.sender.stop(); ears.forEach { $0.stop() } }
            func begin(_ i: Int) -> Bool {
                speaker.sender.begin(.test(Loopback.audioGroup(31 + i), port, id: UInt64(i)), from: TestSource())
            }
            #expect((0..<8).allSatisfy(begin) && !begin(8))
            #expect(await until { (0..<8).allSatisfy { speaker.state(UInt64($0)) == .sending } })
            #expect(!begin(8) && speaker.state(8) == nil)
            // One of them again: the place of the one before is not free yet, but it does not count.
            #expect(begin(3) && speaker.state(3) == .listening)
            #expect(await until { speaker.state(3) == .sending })
            speaker.sender.end(0)
            #expect(begin(8))
            #expect(await until { speaker.state(8) == .sending && speaker.sender.status.count == 8 })
            ears.forEach { $0.forget() }
            await pause(0.3)
            #expect(ears[0].count == 0 && ears.dropFirst().allSatisfy { $0.count > 200 })
        }

        /// Stopped and begun again, while the source is still busy with the last block.
        @Test func theSourceIsNeverCalledTwiceAtTheSameTime() async {
            let (speaker, source, here) = (Speaker(listenFor: 0.2), TestSource(), Eavesdropper(one, port))
            defer { source.letGo(); speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: source)
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            #expect(await source.hold())
            for _ in 0..<3 {
                speaker.sender.stop()
                speaker.sender.begin(.test(one, port), from: source)
            }
            let before = source.count
            // Long enough for a new one to send.
            await pause(1.5)
            #expect(source.count == before && source.overlaps.load(ordering: .relaxed) == 0)
            source.letGo()
            #expect(await until { speaker.state() == .sending && source.count > before + 500 })
            #expect(source.overlaps.load(ordering: .relaxed) == 0)
        }

        /// The real-time thread does not get its turn for 160 ms. That must not stay hidden, and what cannot
        /// be made up for is left out.
        @Test("Section 6: a computer that was stuck shows in the status") func stuck() async throws {
            let (speaker, source, here) = (Speaker(), TestSource(constant: 0.4), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: source)
            #expect(await until { speaker.state() == .sending && here.count > 100 })
            _ = speaker.sender.status
            await source.suspendThread(for: 0.16)
            await pause(0.3)
            let lateness = speaker.sender.status[7]?.lateness ?? 0
            #expect(lateness > 150 * FrameTime.millisecond, "\(lateness)")
            await pause(0.1)
            #expect((speaker.sender.status[7]?.lateness ?? .max) < 50 * FrameTime.millisecond)
            // The numbers of the packets go on, and the timestamps have jumped. Then it begins from silence.
            let all = here.all
            let jump = try #require(zip(all, all.dropFirst()).enumerated().first { _, pair in
                pair.1.packet?.timestamp != pair.0.packet.map { $0.timestamp &+ 48 }
            })
            let (before, after) = (try #require(jump.element.0.packet), try #require(jump.element.1.packet))
            #expect(after.sequenceNumber == before.sequenceNumber &+ 1)
            #expect((after.timestamp &- before.timestamp) % 48 == 0)
            #expect(abs(Int(all.last!.arrival - all[0].arrival) / 1_000_000
                    - Int(all.last!.packet!.timestamp &- all[0].packet!.timestamp) / 48) < 10)
            let left = channel(0, of: 2, all[(jump.offset + 1)...].flatMap { $0.samples() })
            #expect(largestStep([0] + left) <= fadingStep(0.4) && left.last == 3_355_443)
        }

        // MARK: The real-time thread

        /// Everything that can happen to it while it runs. Nothing of it may allocate or free memory.
        @Test("Architecture: the sending thread allocates no memory") func neverAllocates() async {
            let (speaker, source) = (Speaker(), TestSource())
            defer { speaker.sender.stop() }
            speaker.sender.begin(.test(one, port, channels: 8), from: source)
            #expect(await until { speaker.state() == .sending && source.count > 100 })
            let thread = source.thread.load(ordering: .relaxed)
            let begin = source.count
            var seen: Set<String> = []
            func note(_ name: String, _ isTrue: () -> Bool) async { if await until(6, isTrue) { seen.insert(name) } }
            let allocations = await AllocationCounter.count(on: thread) {
                // Streams come, begin again and go.
                for id in 1...6 as ClosedRange<UInt64> {
                    speaker.sender.begin(
                        .test(Loopback.audioGroup(40 + Int(id)), port, id: id, format: id % 2 == 0 ? .l16 : .l24,
                              channels: Int(id)), from: TestSource())
                }
                await note("come") { (1...6).allSatisfy { speaker.state($0) == .sending } }
                speaker.sender.begin(.test(two, port, id: 1), from: TestSource())
                await note("again") { speaker.state(1) == .sending }
                for id in 2...6 as ClosedRange<UInt64> { speaker.sender.end(id) }
                await note("go") { speaker.sender.status.count == 2 }
                source.isEmpty.store(true, ordering: .relaxed)
                await pause(0.1)
                source.isEmpty.store(false, ordering: .relaxed)
                // The cable goes and comes back, and then the adapter, with another address.
                speaker.pretence.unplugCable()
                await note("unplugged") { speaker.state() == .problem(.noAddress) }
                speaker.pretence.plugIn()
                await note("back") { speaker.state() == .sending }
                speaker.pretence.unplugAdapter()
                await note("no adapter") { speaker.state() == .problem(.noInterface) }
                speaker.pretence.plugIn(address("192.0.2.1"))
                await note("listens again") { speaker.state() == .listening }
                await note("another network") { speaker.state() == .sending && speaker.state(1) == .sending }
                // Sending fails, and works again.
                speaker.pretence.breakSocket(of: one, isEar: false)
                await note("broken") { speaker.state() == .problem(.system(ENOTSOCK)) }
                await note("replaced") { speaker.state() == .sending }
                // The computer is stuck for a moment.
                if await source.hold() { await pause(0.05) }
                source.letGo()
                await note("stuck") { (speaker.sender.status[7]?.lateness ?? 0) > 30 * FrameTime.millisecond }
            }
            #expect(allocations == 0)
            // Otherwise this test would prove nothing. That the counter sees something is shown elsewhere.
            #expect(seen == [
                "come", "again", "go", "unplugged", "back", "no adapter", "listens again", "another network",
                "broken", "replaced", "stuck",
            ])
            #expect(source.count > begin + 2000)
            #expect(thread != 0 && source.thread.load(ordering: .relaxed) == thread)
        }
    }
}
