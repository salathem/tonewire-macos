// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireAudio
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

/// A sound card that does not exist and plays what comes from the network, with the clock of this computer.
private final class ListeningCard: Sendable {
    private static let frames = 64
    let card = NetworkToCard(rate: 48_000, channels: 1)!
    private let isOver = Atomic(false)
    private let heard = Mutex<[Float]>([])

    /// `delay` in milliseconds: exactly this one, as if somebody had chosen it.
    init(delay: Int64) {
        card.isMinimumExact = true
        card.minimumDelay = delay * FrameTime.millisecond
        card.connect(NetworkChannel(slot: 0, channel: 0), to: 0)
        run("Card that listens") { [self] in
            var block = [Float](repeating: 0, count: Self.frames)
            let (beginning, length) = (HostClock.now, Double(Self.frames) / 48_000 * 1e9)
            var count = 0.0
            while !isOver.load(ordering: .relaxed) {
                mach_wait_until(HostClock.ticks(at: beginning + Int64(count * length)))
                count += 1
                block.withUnsafeMutableBufferPointer { block in
                    card.render(frames: Self.frames, at: beginning + Int64(count * length)) { _ in
                        (block.baseAddress!, 1)
                    }
                }
                heard.withLock { $0 += block }
            }
        }
    }

    func stop() { isOver.store(true, ordering: .relaxed) }
    func forget() { heard.withLock { $0 = [] } }
    var sound: [Float] { heard.withLock { $0.map(\.self) } }
    var dropouts: Int { card.status.dropouts }
}

extension LoopbackTests {
    /// SPEC section 6: this computer has no time for the sending thread. Over the loopback interface, in real
    /// time.
    @Suite struct StallTests {
        private let port = Loopback.freePort()
        private let one = Loopback.audioGroup(1)

        /// Every packet goes out with its own time, in the right order, in small groups, and soon.
        @Test("Everything goes out afterwards", arguments: [3, 13, 27, 90])
        func madeUpFor(stall: Int) async throws {
            let speaker = Speaker()
            let sources = (0..<3).map { _ in TestSource(constant: 0.4) }
            let here = (1...3).map { Eavesdropper(Loopback.audioGroup($0), port) }
            defer { speaker.sender.stop(); here.forEach { $0.stop() } }
            for (i, source) in sources.enumerated() {
                speaker.sender.begin(
                    .test(Loopback.audioGroup(i + 1), port, id: UInt64(i + 7), channels: 8), from: source)
            }
            #expect(await until { here.allSatisfy { $0.count > 300 } })
            let before = try #require(speaker.sender.status[7]?.gaps)
            let begin = sources[0].count
            await sources[0].suspendThread(for: Double(stall) / 1000)
            await pause(0.4)
            let gaps = try #require(speaker.sender.status[7]?.gaps)
            let (calls, times) = (sources[0].callTimes, sources[0].blockTimes)
            // How late each packet was, in milliseconds. The first one that is late tells how long it really
            // was.
            let late = zip(calls, times).map { Double($0 - $1) / 1e6 - 1 }
            let first = try #require(late.indices.dropFirst(begin - 5).max { late[$0] < late[$1] })
            let last = try #require(late.indices.dropFirst(first).first { late[$0] < 1 })
            let took = Double(calls[last] - calls[first]) / 1e6
            print("""
                Stuck for \(late[first].text()) ms: \(last - first) packets made up for in \
                \(took.text()) ms, \(gaps.leftOut) left out
                """)
            #expect(late[first] > Double(stall) - 1.5 && took <= late[first] / 4 + 1.5)
            // In every stream, and everything with its own time: nothing is missing, not even for a moment.
            for ear in here {
                let packets = ear.all.compactMap(\.packet)
                #expect(zip(packets, packets.dropFirst()).allSatisfy {
                    $1.timestamp == $0.timestamp &+ 48 && $1.sequenceNumber == $0.sequenceNumber &+ 1
                })
                #expect(left(ear.all, of: 8).suffix(48 * 300).allSatisfy { $0 == 3_355_443 })
            }
            #expect(zip(times, times.dropFirst()).allSatisfy { abs($1 - $0 - 1_000_000) < 2000 })
            // No more than four at once, and then a little air.
            for i in first..<max(first, last - 4) {
                #expect(calls[i + 4] - calls[i] > 550_000, "\(i - first)")
            }
            #expect(gaps.leftOut == 0 && gaps.refused == 0)
            if stall > 6 {
                #expect(gaps.longestStall >= Int64(stall - 2) * 1_000_000)
                // One is one, however many packets are late because of it.
                #expect((1...4).contains(gaps.stalls - before.stalls), "\(gaps.stalls - before.stalls)")
            }
        }

        @Test("Too long: left out, counted, and on with the time of now") func leftOut() async throws {
            let (speaker, source, here) = (Speaker(), TestSource(constant: 0.4), Eavesdropper(one, port))
            defer { speaker.sender.stop(); here.stop() }
            speaker.sender.begin(.test(one, port), from: source)
            #expect(await until { speaker.state() == .sending && here.count > 300 })
            await source.suspendThread(for: 0.3)
            await pause(0.4)
            let gaps = try #require(speaker.sender.status[7]?.gaps)
            print("Stuck for 300 ms: \(gaps)")
            #expect(gaps.stalls >= 1 && (290_000_000...400_000_000).contains(gaps.longestStall))
            #expect((290...400).contains(gaps.leftOut) && gaps.refused == 0)
            let packets = here.all.compactMap(\.packet)
            // The numbers count what was sent, so they go on. Only the timestamps show what is missing.
            #expect(zip(packets, packets.dropFirst()).allSatisfy {
                $1.sequenceNumber == $0.sequenceNumber &+ 1
            })
            let jumps = zip(packets, packets.dropFirst()).map { Int($1.timestamp &- $0.timestamp) / 48 - 1 }
            #expect(jumps.reduce(0, +) == gaps.leftOut && jumps.max()! >= 290)
            let place = try #require(jumps.indices.max { jumps[$0] < jumps[$1] })
            let after = left(here.all.dropFirst(place + 1))
            #expect(largestStep([0] + after) <= fadingStep(0.4) && after.last == 3_355_443)
        }

        /// It only helps as long as the stall is shorter than what the listener has in reserve.
        @Test("What a listener hears of it", arguments: [Int64(20), 50])
        func listeners(delay: Int64) async throws {
            let (speaker, source) = (Speaker(), TestSource(constant: 0.4))
            let listener = ListeningCard(delay: delay)
            let receiver = StreamReceiver(
                interface: Loopback.interface, streams: [WantedStream(0, one, port, channels: 2)],
                sink: listener.card)
            receiver.start()
            defer { speaker.sender.stop(); receiver.stop(); listener.stop() }
            speaker.sender.begin(.test(one, port), from: source)
            let full = Float(3_355_443) / 8_388_608
            func isPlaying() -> Bool { listener.sound.suffix(4800).allSatisfy { abs($0 - full) < 1e-5 } }
            #expect(await until(10) { listener.sound.count > 48_000 && isPlaying() })
            for stall in [3, 13, 27, 90, 300] {
                var (tries, dropouts, silent, reserve) = (0, 0, 0.0, 0.0)
                // If this computer really had no time, the attempt says nothing.
                repeat {
                    tries += 1
                    listener.forget()
                    _ = listener.card.takeLeastReserve()
                    let before = listener.dropouts
                    await source.suspendThread(for: Double(stall) / 1000)
                    await pause(0.3)
                    dropouts = listener.dropouts - before
                    reserve = Double(listener.card.takeLeastReserve() ?? 0) / 1e6
                    silent = Double(listener.sound.count { abs($0 - full) > 1e-5 }) / 48
                    #expect(await until(10) { isPlaying() }, "\(stall)")
                } while stall < Int(delay) - 5 && dropouts > 0 && tries < 3
                print("""
                    Latency \(delay) ms, stuck for \(stall) ms: \(dropouts) dropouts, \(silent.text()) ms \
                    not as loud as before, at least \(reserve.text()) ms in reserve, attempt \(tries)
                    """)
                if stall < Int(delay) - 5 {
                    #expect(dropouts == 0 && silent == 0, "\(stall)")
                } else if stall > Int(delay) + 5 {
                    #expect(dropouts > 0 && silent > 0, "\(stall)")
                }
            }
        }

        /// Nobody can make a real system run out of room on purpose, so this only checks how it is counted.
        @Test("Packets that the system does not take are counted") func refused() {
            let stream = OutgoingStream(.test(one, port), from: TestSource(constant: 0))
            for number in [0, ENOBUFS, EAGAIN, ENOBUFS, EHOSTDOWN, EPERM, 0] { stream.noteResult(number) }
            #expect(stream.gaps == SendingGaps(refused: 3) && stream.error.load(ordering: .relaxed) == 0)
        }
    }
}

/// The first channel, as it went over the network.
private func left(_ heard: some Sequence<Eavesdropper.Heard>, of channels: Int = 2) -> [Int32] {
    channel(0, of: channels, heard.flatMap { $0.samples() })
}
