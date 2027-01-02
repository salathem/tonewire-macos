// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireCore
import TonewireTestSupport
@testable import TonewireNet

private let bothOptions = [SO_REUSEADDR, SO_REUSEPORT]

/// Another program on the same port, like the driver of another device: bound to all addresses. It notes
/// which numbers arrive.
private final class Neighbour: Sendable {
    let heard = Mutex<Set<UInt32>>([])
    private let isClosing = Atomic(false)
    private let descriptor: Int32

    /// `nil`: the port is not to be had.
    init?(port: UInt16, groups: [String], options: [Int32] = bothOptions, address: UInt32 = INADDR_ANY) {
        descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var yes: Int32 = 1
        var reserve: Int32 = 1 << 20
        var place = Loopback.socketAddress(address, port)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &reserve, 4)
        for option in options { setsockopt(descriptor, SOL_SOCKET, option, &yes, 4) }
        let works = withUnsafePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard works else {
            close(descriptor)
            return nil
        }
        for group in groups { precondition(Loopback.join(descriptor, group)) }
        run("Neighbour") { [self] in
            var bytes = [UInt8](repeating: 0, count: 2000)
            while !isClosing.load(ordering: .relaxed) {
                var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 50) > 0 else { continue }
                // Only what is no audio: four bytes with a number.
                guard recv(descriptor, &bytes, 2000, 0) == 4 else { continue }
                let number = bytes[..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                heard.withLock { _ = $0.insert(number) }
            }
            close(descriptor)
        }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
}

private func bytes(of number: UInt32) -> [UInt8] { (0..<4).map { UInt8(number >> UInt32(24 - 8 * $0) & 255) } }

/// Sends the neighbours a number every millisecond, to every address.
private final class NeighbourPost: Sendable {
    private let isClosing = Atomic(false)
    private let count = Atomic(-1)

    init(port: UInt16, to addresses: [UInt32], from first: UInt32) {
        run("Post for the neighbours") { [self] in
            let post = LoopbackPost()
            let targets = addresses.map { post.target($0, port) }
            var number = first
            while !isClosing.load(ordering: .relaxed) {
                for target in targets {
                    target.send(bytes(of: number))
                    number += 1
                }
                usleep(1000)
            }
            count.store(Int(number - first), ordering: .releasing)
        }
    }

    /// How many it sent.
    func stop() async -> Int {
        isClosing.store(true, ordering: .relaxed)
        _ = await until { count.load(ordering: .acquiring) >= 0 }
        return count.load(ordering: .relaxed)
    }
}

/// How many of the numbers sent while `body` runs do not arrive at every neighbour. `first` is the first
/// number, so that two of these can run at the same time.
private func missing(
    at neighbours: [Neighbour], _ port: UInt16, sentTo addresses: [UInt32], from first: UInt32 = 0,
    while body: () async -> Void
) async -> (sent: Int, missing: Int) {
    let post = NeighbourPost(port: port, to: addresses, from: first)
    await body()
    let sent = await post.stop()
    let all = Set(first..<first + UInt32(sent))
    func missing() -> Int { neighbours.reduce(0) { $0 + $1.heard.withLock { all.subtracting($0).count } } }
    _ = await until(2) { missing() == 0 }
    return (sent, missing())
}

extension LoopbackTests {
    /// SPEC section 3: the port belongs to others too, and nobody loses anything because of us.
    @Suite struct SharingTests {
        private let port = Loopback.freePort()
        private let ours = Loopback.group(1)
        private let second = Loopback.group(2)
        private let others = Loopback.group(9)
        private func number(_ group: String) -> UInt32 { address(group) }

        /// Two others are there before us, and one of them is also in our group.
        @Test("Section 3: next to another program") func nextToAnotherProgram() async throws {
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let stranger = try #require(Neighbour(port: port, groups: [others]))
            let member = try #require(Neighbour(port: port, groups: [others, ours]))
            let listener = Listener([WantedStream(0, ours, port)])
            defer { stranger.stop(); member.stop(); talkers.stop(); listener.receiver.stop() }
            var isPlaying = false
            var isPlayingAgain = false
            let result = await missing(at: [stranger, member], port, sentTo: [number(others)]) {
                let toUs = await missing(at: [member], port, sentTo: [number(ours)], from: 1_000_000) {
                    await pause(0.2)
                    listener.receiver.start()
                    isPlaying = await until { listener.isPlaying() }
                    await pause(0.3)
                    listener.receiver.stop()
                    await pause(0.2)
                    listener.receiver.start()
                    isPlayingAgain = await until { listener.isPlaying() }
                    // In the middle of it we get another stream.
                    listener.receiver.want([WantedStream(0, ours, port), WantedStream(1, second, port)])
                    await pause(0.3)
                    listener.receiver.stop()
                    await pause(0.2)
                }
                #expect(toUs.sent > 1000 && toUs.missing == 0, "\(toUs)")
            }
            #expect(isPlaying && isPlayingAgain && result.sent > 1000 && result.missing == 0, "\(result)")
        }

        /// The same with what goes to this computer alone: we get nothing of it, and a program that was there
        /// before us misses nothing.
        @Test("Section 3: what is meant for this computer stays with the others")
        func takesNothingMeantForThisComputer() async throws {
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let neighbour = try #require(Neighbour(port: port, groups: []))
            let listener = Listener([WantedStream(0, ours, port)])
            defer { neighbour.stop(); talkers.stop(); listener.receiver.stop() }
            let result = await missing(at: [neighbour], port, sentTo: [Loopback.address]) {
                await pause(0.2)
                listener.receiver.start()
                #expect(await until { listener.isPlaying() })
                await pause(0.3)
                listener.receiver.stop()
                await pause(0.2)
            }
            #expect(result.sent > 500 && result.missing == 0, "\(result)")
        }

        /// If the other program only comes after us, one of the two options is enough for it. Some drivers open
        /// eight sockets.
        @Test("Section 3: another program comes after us", arguments: [bothOptions, [SO_REUSEADDR], [SO_REUSEPORT]])
        func anotherComesAfterUs(options: [Int32]) async throws {
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let listener = Listener([WantedStream(0, ours, port)])
            defer { talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            // With `SO_REUSEADDR` alone macOS does not give away the same port for all addresses twice, also
            // without us. Then it is one socket.
            let neighbours = try (0..<(options.contains(SO_REUSEPORT) ? 8 : 1)).map { i in
                try #require(Neighbour(port: port, groups: [Loopback.group(20 + i), ours], options: options))
            }
            defer { neighbours.forEach { $0.stop() } }
            let result = await missing(at: neighbours, port, sentTo: [number(ours)]) { await pause(0.4) }
            #expect(result.sent > 200 && result.missing == 0, "\(result)")
            // What goes to this computer alone is for one of them, and never for us.
            let alone = Set(1_000_000..<UInt32(1_000_300))
            let target = LoopbackPost().target(Loopback.address, port)
            for number in alone.sorted() {
                target.send(bytes(of: number))
                if number % 50 == 0 { await pause(0.01) }
            }
            #expect(await until(2) {
                alone.subtracting(neighbours.flatMap { $0.heard.withLock { Array($0) } }).isEmpty
            })
            #expect(listener.isPlaying() && listener.status()?.stream.lost == 0)
        }

        /// Another one that does it like we do, and is bound to the very same group. Even if it only knows one of
        /// the two options, both get everything, no matter who comes first.
        @Test("Section 3: another program is bound to the same group",
              arguments: [[SO_REUSEADDR], [SO_REUSEPORT]], [true, false])
        func anotherAtTheSameGroup(options: [Int32], comesFirst: Bool) async throws {
            func new() throws -> Neighbour {
                try #require(Neighbour(port: port, groups: [ours], options: options, address: number(ours)))
            }
            var neighbour = comesFirst ? try new() : nil
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let listener = Listener([WantedStream(0, ours, port)])
            defer { neighbour?.stop(); talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            if !comesFirst { neighbour = try new() }
            let other = try #require(neighbour)
            let result = await missing(at: [other], port, sentTo: [number(ours)]) { await pause(0.3) }
            #expect(result.sent > 100 && result.missing == 0, "\(result)")
            #expect(listener.isPlaying() && listener.status()?.stream.lost == 0)
        }

        /// Without any option it wants the port all for itself. If it comes after us, it does not get it.
        @Test func withoutOptionsItMustComeBeforeUs() async throws {
            let group = Loopback.group(207)
            let listener = Listener([WantedStream(0, group, port)])
            listener.receiver.start()
            #expect(await until { !Loopback.memberships(group).isEmpty })
            #expect(Neighbour(port: port, groups: [], options: []) == nil)
            // When we no longer listen, it works.
            listener.receiver.stop()
            var later: Neighbour?
            #expect(await until {
                later = Neighbour(port: port, groups: [], options: [])
                return later != nil
            })
            later?.stop()
        }

        /// A program that does not want to share the port. Bound to all addresses it does not disturb us, and
        /// we do not disturb it: our socket only listens to the address of the group.
        @Test func whoDoesNotShareKeepsEverything() async throws {
            let neighbour = try #require(Neighbour(port: port, groups: [others, ours], options: []))
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let listener = Listener([WantedStream(0, ours, port)])
            defer { neighbour.stop(); talkers.stop(); listener.receiver.stop() }
            var isPlaying = false
            let targets = [Loopback.address, number(others), number(ours)]
            let result = await missing(at: [neighbour], port, sentTo: targets) {
                await pause(0.2)
                listener.receiver.start()
                isPlaying = await until { listener.isPlaying() }
                await pause(0.5)
            }
            #expect(isPlaying && result.missing == 0 && result.sent > 1000, "\(result)")
        }

        /// If somebody keeps exactly this address for itself, it does not work. After that it works by itself.
        @Test func portTaken() async throws {
            let neighbour = try #require(
                Neighbour(port: port, groups: [ours], options: [], address: number(ours)))
            let talkers = LoopbackTalkers(port: port, [ours: TestTalker()])
            let listener = Listener([WantedStream(0, ours, port)])
            defer { neighbour.stop(); talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.status()?.problem == .portTaken })
            await pause(0.5)
            #expect(listener.status()?.problem == .portTaken && listener.sink.count == 0)
            neighbour.stop()
            #expect(await until(8) { listener.isPlaying() })
        }

        /// A `NetworkClock` has to open its ports for all addresses. Others still get everything that goes to
        /// a group. What goes to this computer alone, the system gives to whoever was there first.
        @Test("Section 7: a network clock next to other programs") func aNetworkClockNextToOthers() async throws {
            let clocks = LoopbackClocks([LoopbackClocks.Device(1, ahead: 0)])
            let clock = clocks.follower()
            defer { clocks.stop(); clock.stop() }
            for port in clocks.ports {
                let first = try #require(Neighbour(port: port, groups: [others, LoopbackClocks.group]))
                var later: Neighbour?
                defer { first.stop(); later?.stop() }
                let targets = [others, LoopbackClocks.group].map(number)
                let result = await missing(at: [first], port, sentTo: targets + [Loopback.address]) {
                    await pause(0.2)
                    clock.start()
                    #expect(await until { clock.status == .following(clocks.name(0)) })
                    await pause(0.3)
                }
                #expect(result.sent > 1000 && result.missing == 0, "\(result)")
                let last = try #require(Neighbour(port: port, groups: [others, LoopbackClocks.group]))
                later = last
                let after = await missing(at: [first, last], port, sentTo: targets, from: 1_000_000) {
                    await pause(0.3)
                }
                #expect(after.sent > 200 && after.missing == 0, "\(after)")
                // All that rubbish on its ports does not disturb it.
                #expect(clock.status == .following(clocks.name(0)))
                // On the next port the other one must be there first again.
                clock.stop()
                await pause(0.5)
            }
        }

        // MARK: Case 11

        /// Another stream on the same port, louder, for a group that another program in this computer has
        /// joined. And one for this computer alone.
        @Test("Section 2, case 11: a packet for another address on the same port is ignored")
        func otherAddressesAreIgnored() async throws {
            let loud = TestTalker(ssrc: 2, sound: sine(level: 0.9))
            let quiet = TestTalker(ssrc: 1, sound: sine(level: 0.25))
            let talkers = LoopbackTalkers(port: port, [ours: quiet, others: loud])
            let member = try #require(Neighbour(port: port, groups: [others]))
            let listener = Listener([WantedStream(0, ours, port), WantedStream(1, second, port)])
            defer { member.stop(); talkers.stop(); listener.receiver.stop() }
            listener.receiver.start()
            #expect(await until { listener.isPlaying() })
            let target = LoopbackPost().target(Loopback.address, port)
            for i in 0..<300 { target.send(loud.bytes(Int64(i) * 48, UInt16(i))) }
            await pause(1)
            let status = listener.status()
            #expect(status?.stream == StreamStatus(state: .playing) && abs((status?.peak ?? 1) - 0.25) < 0.01)
            // Nothing at all came for the second one.
            #expect(listener.status(1) == ReceptionStatus())
        }

        /// The binding alone is not enough: this socket hears everything on its port, like one of another
        /// system would. Only the destination in the packet tells them apart.
        @Test("Section 2, case 11: the destination of every packet is checked, not only the port")
        func theDestinationIsChecked() throws {
            let socket = try GroupSocket(group: number(ours), port: port, localAddress: INADDR_ANY)
            defer { socket.close() }
            let interface = if_nametoindex(Loopback.interface)
            try socket.join(on: interface)
            // The same socket is also in the other group.
            #expect(Loopback.join(socket.descriptor, others))
            let post = LoopbackPost()
            let packet = UnsafeMutableRawBufferPointer.allocate(byteCount: GroupSocket.packetLimit, alignment: 16)
            let details = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.detailsLimit, alignment: 16)
            defer {
                packet.deallocate()
                details.deallocate()
            }
            for (i, target) in [number(ours), number(others), Loopback.address, number(ours)].enumerated() {
                let before = HostClock.now
                post.target(target, port).send([UInt8](repeating: UInt8(i), count: 20 + i))
                var event = pollfd(fd: socket.descriptor, events: Int16(POLLIN), revents: 0)
                #expect(poll(&event, 1, 2000) == 1)
                let after = HostClock.now
                // It is about when it arrived, not when somebody reads it.
                usleep(1000)
                switch socket.read(packet, details: details) {
                case .packet(let length, let source, let arrival):
                    #expect(target == number(ours) && length == 20 + i && packet[0] == UInt8(i))
                    #expect(source == Loopback.address)
                    #expect((before...after).contains(arrival))
                case .foreign: #expect(target != number(ours))
                case .nothing, .broken: Issue.record("Packet \(i) did not arrive")
                }
                guard case .nothing = socket.read(packet, details: details) else {
                    Issue.record("There was more than one packet")
                    return
                }
            }
        }
    }
}
