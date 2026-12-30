// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
import TonewireTestSupport
@testable import TonewireAudio
@testable import TonewireEngine
@testable import TonewireNet

/// A real `StreamSender` and a real `NetworkClock`, but only on the loopback interface.
///
/// **The only way for a test of the engine to get anything that sends.** It ends the whole program, before
/// any socket for sending is open, unless the interface really is the loopback. No packet reaches further
/// than zero, and none goes to a port that audio, announcements or network clocks use.
final class LoopbackNetwork: Sendable {
    static let name = "lo0"
    static let address = UInt32(INADDR_LOOPBACK)
    private static let range = Int.random(in: 1...254)
    private static let forbiddenPorts: Set<UInt16> = [319, 320, 5004, 5005, 9875]
    /// To these groups a `StreamSender` may send. Every run takes others.
    static func group(_ number: Int) -> String { "239.253.\(range).\(number)" }
    private static let clockGroup = TonewireTestSupport.address("239.255.\(range).130")

    let port = freePort()
    let announcementPort = freePort()
    private let clockPorts = [freePort(), freePort()]
    /// Where the interface says it is. `nil`: it is gone.
    private let place = Mutex<UInt32??>(.some(address))
    private let isWiFi = Atomic(false)
    /// Ahead of the clock of this computer.
    private let ahead: Int64 = 1_798_761_600 * FrameTime.second
    private let hasClock = Atomic(false)
    private let routerNumber = Atomic(1)
    /// What macOS says about the router. `silent`: it names one that does not answer. `heard`: the same, but
    /// it is in the table of neighbours.
    enum Router { case known, silent, heard, none }
    let routerState = Mutex(Router.known)
    /// So many times faster time passes for the rules of the network.
    let speed = Atomic(1)
    private let began = HostClock.now
    /// Takes the place of a `NetworkWatch` for whoever has none.
    private let permit = SendPermit()
    private let isClosing = Atomic(false)

    init() {
        Self.mustBeLoopback()
        permit.set(connection: 1, sound: true, clock: true)
        precondition(startThread("Clock of a test") { [self] in giveTime() } == 0)
    }

    /// Only this ends its thread.
    func close() { isClosing.store(true, ordering: .relaxed) }

    // MARK: - What can happen

    func startClock() { hasClock.store(true, ordering: .relaxed) }
    func stopClock() { hasClock.store(false, ordering: .relaxed) }
    func unplugCable() { place.withLock { $0 = .some(nil) } }
    func unplugAdapter() { place.withLock { $0 = nil } }
    func plugIn(_ address: UInt32 = address) { place.withLock { $0 = address } }

    // MARK: - For the engine

    /// Everything an engine works with. Only the card does not exist.
    ///
    /// `desk`: without one, everything is allowed. `cue`: somebody can listen.
    func parts(_ card: PretendedCard, _ desk: SystemDesk? = nil, _ cue: SystemCue? = nil) -> Worker.Parts {
        Worker.Parts(
            card: card,
            openOutlet: { [self] interface in
                guard let watch = desk?.watch(at: interface) else { return open(interface) }
                return Outlet(clock: nil, sender: sender(watch.permit, watch.clock))
            },
            openInlet: { [self] in listen(into: $1, through: cue?.tap($1) ?? $1) }, openSearch: search,
            desk: desk ?? NoDesk(), tap: { cue?.tap($0, slot: $1) ?? $0 })
    }

    /// A real desk with a real `NetworkWatch`, but the network that it sees is the one of `router`.
    func desk(
        _ networks: [KnownNetwork] = [],
        store: @escaping @Sendable ([KnownNetwork]) throws -> Void = { _ in }
    ) -> SystemDesk {
        let outputs = PretendedOutputs()
        return SystemDesk(
            AudioDeviceClock(uid: nil, outputs), DeviceList { [] }, networks, store
        ) { [self] _, networks in
            Self.mustBeLoopback()
            let setup = NetworkWatch.Setup(
                interface: Self.name, place: look, sighting: { [self] _, ours in sighting(ours) },
                isWiFi: { _ in false }, slept: { 0 }, secondsSince1970: { 1_798_761_600 },
                now: { [self] in
                    began + (HostClock.now - began) * Int64(speed.load(ordering: .relaxed))
                })
            return NetworkRoom(watch: NetworkWatch(setup, networkClock(), networks, false))
        }
    }

    /// The last byte of the hardware address of the router. Another one is another network.
    var router: UInt8 {
        get { UInt8(routerNumber.load(ordering: .relaxed)) }
        set { routerNumber.store(Int(newValue), ordering: .relaxed) }
    }

    private func sighting(_ ours: UInt32?) -> NetworkSighting {
        let hardware = "0:0:5e:0:53:" + String(router, radix: 16)
        let isLinked = place.withLock { if case .some(.some) = $0 { true } else { false } }
        let router: NetworkSighting.Router = switch routerState.withLock(\.self) {
        case .known: .known(hardware: hardware, address: "192.0.2.1")
        case .silent: .expected
        case .heard: .heard(hardware: hardware, address: "192.0.2.1", age: 0)
        case .none: .none
        }
        return NetworkSighting(
            isLinked: isLinked, address: ours, mask: TonewireTestSupport.address("255.0.0.0"), router: router)
    }

    private func networkClock() -> NetworkClock {
        Self.mustBeLoopback()
        return NetworkClock(NetworkClock.Source(
            interface: Self.name, group: Self.clockGroup, ports: clockPorts, look: look))
    }

    /// Another program that has both ports of the clock for itself alone, until it is closed.
    func takeClockPorts() -> [Int32] {
        clockPorts.map { port in
            let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            var place = GroupSocket.address(in_addr(s_addr: INADDR_ANY), port)
            let works = withUnsafePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            precondition(works, "Somebody else was faster")
            return descriptor
        }
    }

    private func listen(
        into fromNetwork: StreamInputs, through sink: any BlockSink
    ) -> any StreamInlet {
        Self.mustBeLoopback()
        let receiver = StreamReceiver(streams: []) { [self] streams in
            Reception(interface: Self.name, streams: streams, sink: sink, look: look)
        }
        receiver.start()
        return Inlet(receiver: receiver, fromNetwork: fromNetwork)
    }

    private struct Inlet: StreamInlet {
        let receiver: StreamReceiver
        let fromNetwork: StreamInputs
        func want(_ streams: [WantedStream]) { receiver.want(streams) }
        func set(_ timings: [Receiver.Timing]) { receiver.set(timings) }
        func stop() { receiver.stop() }
        var status: [Int: ReceptionStatus] { receiver.status }
        func takePeak(of channel: NetworkChannel) -> Float { fromNetwork.takePeak(of: channel) }
    }

    @Sendable func search(_: String) -> any StreamSearch {
        Self.mustBeLoopback()
        return NetworkSearch(StreamFinder(StreamFinder.Source(
            interface: Self.name, port: announcementPort, look: look)))
    }

    @Sendable private func look(_: String) -> NetworkPlace? {
        let interface = if_nametoindex(Self.name)
        return place.withLock(\.self).map { NetworkPlace(interface: interface, address: $0) }
    }

    /// The name of the interface does not matter: it always is the loopback.
    @Sendable func open(_: String) -> any StreamOutlet {
        let clock = networkClock()
        clock.start()
        return Outlet(clock: clock, sender: sender(permit, clock))
    }

    private func sender(_ permit: SendPermit, _ clock: NetworkClock) -> StreamSender {
        Self.mustBeLoopback()
        let ours: @Sendable () -> UInt32?? = { [self] in place.withLock(\.self) }
        let interface = if_nametoindex(Self.name)
        return StreamSender(Transmission.Setup(
            interface: Self.name, permit: permit, clock: clock, listenFor: FrameTime.second / 2,
            announcementPort: announcementPort,
            look: { _ in ours().map { SendPlace(interface: interface, address: $0, hardwareAddress: nil) } },
            isWiFi: { _ in false },
            open: { target, place, dscp, ticket throws(GroupSocket.Failure) in
                try Self.socket(to: target, place.interface, dscp, ticket)
            }))
    }

    private struct Outlet: StreamOutlet {
        /// `nil`: somebody else takes care of it.
        let clock: NetworkClock?
        let sender: StreamSender
        func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
            sender.begin(stream, from: source)
        }
        func stop() {
            sender.stop()
            clock?.stop()
        }
        var status: [UInt64: SendingStatus] { sender.status }
    }

    private static func socket(
        to target: SendTarget, _ interface: UInt32, _ dscp: UInt8, _ ticket: SendPermit.Ticket
    ) throws(GroupSocket.Failure) -> SendSocket {
        mustBeLoopback()
        precondition(
            interface == if_nametoindex(name) && !forbiddenPorts.contains(target.port),
            "That would go into the network")
        let place = SendPlace(interface: interface, address: address, hardwareAddress: nil)
        let new = try SendSocket(
            to: target, at: place, dscp: dscp, with: ticket, from: address, reach: 0)
        precondition(new.get(IP_MULTICAST_TTL, UInt8(1)) == 0, "That would reach too far")
        return new
    }

    // MARK: - The clock

    /// Eight times per second, like a real one.
    private func giveTime() {
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        defer { Darwin.close(descriptor) }
        var here = ip_mreqn(
            imr_multiaddr: in_addr(s_addr: 0), imr_address: in_addr(s_addr: 0),
            imr_ifindex: Int32(if_nametoindex(Self.name)))
        var none: UInt8 = 0
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_IF, &here, socklen_t(MemoryLayout<ip_mreqn>.size))
        setsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &none, 1)
        var reach: UInt8 = 99
        var length = socklen_t(1)
        getsockopt(descriptor, IPPROTO_IP, IP_MULTICAST_TTL, &reach, &length)
        precondition(reach == 0 && clockPorts.allSatisfy { !Self.forbiddenPorts.contains($0) })
        var clock = TestClock()
        clock.announcePower = -1
        func send(_ bytes: [UInt8], _ port: UInt16) {
            var target = GroupSocket.address(in_addr(s_addr: Self.clockGroup.bigEndian), port)
            _ = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        var sequence: UInt16 = 0
        while !isClosing.load(ordering: .relaxed) {
            permit.set(connection: 1, sound: true, clock: true)
            if hasClock.load(ordering: .relaxed) {
                sequence &+= 1
                if sequence % 4 == 0 { send(clock.announce(sequence), clockPorts[1]) }
                send(clock.sync(sequence, sent: HostClock.now + ahead), clockPorts[0])
            }
            usleep(125_000)
        }
    }

    // MARK: - Certainty

    /// Ends the whole program if this is any other interface, or none at all.
    static func mustBeLoopback() {
        var list: UnsafeMutablePointer<ifaddrs>?
        precondition(getifaddrs(&list) == 0)
        defer { freeifaddrs(list) }
        var next = list
        var isLoopback = false
        while let entry = next?.pointee {
            next = entry.ifa_next
            if String(cString: entry.ifa_name) == name {
                isLoopback = entry.ifa_flags & UInt32(IFF_LOOPBACK) != 0
            }
        }
        precondition(
            isLoopback && NetworkPlace.now(name)?.address == address, "This is not the loopback interface")
    }

    /// One that nobody uses at the moment.
    private static func freePort() -> UInt16 {
        while true {
            let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
            defer { Darwin.close(descriptor) }
            var place = GroupSocket.address(in_addr(s_addr: address.bigEndian), 0)
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let works = withUnsafeMutablePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            let port = UInt16(bigEndian: place.sin_port)
            if works, port > 10_000, !forbiddenPorts.contains(port) { return port }
        }
    }
}

/// Another program that writes down everything that goes to one group.
final class Listener: Sendable {
    private let everything = Mutex<[(arrival: Int64, bytes: [UInt8])]>([])
    private let isClosing = Atomic(false)

    init(_ group: UInt32, _ port: UInt16) {
        LoopbackNetwork.mustBeLoopback()
        let socket = try! GroupSocket(group: group, port: port)
        try! socket.join(on: if_nametoindex(LoopbackNetwork.name))
        let error = startThread("Listener of a test") { [self] in
            let packet = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.packetLimit, alignment: 16)
            let details = UnsafeMutableRawBufferPointer.allocate(
                byteCount: GroupSocket.detailsLimit, alignment: 16)
            while !isClosing.load(ordering: .relaxed) {
                var event = pollfd(fd: socket.descriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&event, 1, 50) > 0 else { continue }
                if case .packet(let length, _, let arrival) = socket.read(packet, details: details) {
                    let bytes = [UInt8](packet[..<length])
                    everything.withLock { $0.append((arrival, bytes)) }
                }
            }
            socket.close()
            packet.deallocate()
            details.deallocate()
        }
        precondition(error == 0)
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
    func forget() { everything.withLock { $0 = [] } }
    var count: Int { everything.withLock(\.count) }
    var all: [[UInt8]] { everything.withLock { $0.map(\.bytes) } }
    var withTimes: [(arrival: Int64, bytes: [UInt8])] { everything.withLock { $0.map(\.self) } }
    var timestamps: [UInt32] {
        all.compactMap { bytes in bytes.withUnsafeBytes { RTPPacket($0)?.timestamp } }
    }

    /// Of one channel, from -1 to 1. Only for L24.
    func samples(of channel: Int, _ channels: Int) -> [Double] {
        all.flatMap { bytes in
            stride(from: 12 + 3 * channel, to: bytes.count, by: 3 * channels).map { place in
                let number =
                    Int32(bytes[place]) << 24 | Int32(bytes[place + 1]) << 16 | Int32(bytes[place + 2]) << 8
                return Double(number >> 8) / 8_388_608
            }
        }
    }
}

/// A thread that behaves like the one of a card, with a clock 40 millionths too fast. In every turn it gives
/// a block that programs have played, and takes one that they will record. Its blocks are as long as somebody
/// has asked for.
///
/// What it takes is heard one block later, like in Core Audio.
final class CardThread: Sendable {
    /// What programs play, as a function of the time.
    typealias Sound = @Sendable (_ channel: Int, _ time: Int64) -> Float
    private let isClosing = Atomic(false)
    /// The last sample of every input, as a bit pattern.
    private let heard = InlineArray<64, Atomic<UInt32>> { _ in Atomic(0) }
    /// So often an input was another one than expected since `startChecking`.
    private let wrong = Atomic(0)
    private let checked = Atomic(0)
    private let isChecking = Atomic(false)
    /// When the first input went up or down.
    private let steps = Mutex<[Int64]>([])
    private let expected: @Sendable (_ input: Int) -> Float
    /// How far two samples of an input that follow each other were apart at most, and the loudest one, as bit
    /// patterns.
    private let step = Atomic<UInt32>(0), loud = Atomic<UInt32>(0)

    static func value(_ channel: Int) -> Double { Double(channel + 1) / 80 }

    init(
        _ card: PretendedCard, channels: Int, playing sound: Sound? = nil,
        expecting expected: @escaping @Sendable (_ input: Int) -> Float = { Float(CardThread.value($0)) }
    ) {
        self.expected = expected
        let error = startThread("Card of a test", isRealTime: true) { [self] in
            let samples = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * channels)
            let inputs = UnsafeMutablePointer<Float>.allocate(capacity: 4096 * channels)
            defer { samples.deallocate() }
            defer { inputs.deallocate() }
            let frame = 1e9 / (48_000 * (1 + 40e-6))
            let beginning = HostClock.now
            var position = 0.0
            var wasHigh: Bool?
            while !isClosing.load(ordering: .relaxed) {
                let frames = min(4096, card.blockSize)
                let time = beginning + Int64(position * frame)
                let length = Int64(Double(frames) * frame)
                position += Double(frames)
                for i in 0..<frames {
                    let now = time + Int64(Double(i) * frame)
                    for channel in 0..<channels {
                        samples[i * channels + channel] = sound?(channel, now) ?? Float(Self.value(channel))
                    }
                }
                mach_wait_until(HostClock.ticks(at: time + length))
                card.give { toNetwork in
                    toNetwork.take(frames: frames, at: time) { channel in
                        channel < channels ? (UnsafePointer(samples + channel), channels) : nil
                    }
                }
                let later = time + 2 * length
                var hasInputs = false
                card.fill { fromNetwork in
                    hasInputs = true
                    fromNetwork.render(frames: frames, at: later) {
                        ($0 < channels ? inputs + $0 : inputs, channels)
                    }
                }
                if !hasInputs { inputs.update(repeating: 0, count: frames * channels) }
                note(inputs, frames, channels, later, frame, &wasHigh)
            }
        }
        precondition(error == 0)
    }

    private func note(
        _ inputs: UnsafeMutablePointer<Float>, _ frames: Int, _ channels: Int, _ time: Int64, _ frame: Double,
        _ wasHigh: inout Bool?
    ) {
        var (largest, loudest) = (Float(0), Float(0))
        for channel in 0..<channels {
            var last = Float(bitPattern: heard[channel].load(ordering: .relaxed))
            for i in 0..<frames {
                let value = inputs[i * channels + channel]
                (largest, loudest) = (max(largest, abs(value - last)), max(loudest, abs(value)))
                last = value
            }
            heard[channel].store(inputs[(frames - 1) * channels + channel].bitPattern, ordering: .relaxed)
        }
        // These patterns are in the same order as the numbers, because none of them is below zero.
        step.max(largest.bitPattern, ordering: .relaxed)
        loud.max(loudest.bitPattern, ordering: .relaxed)
        for i in 0..<frames {
            let value = inputs[i * channels]
            guard value > 0.2 else {
                wasHigh = nil
                continue
            }
            let isHigh = value > 0.375
            if let wasHigh, wasHigh != isHigh {
                steps.withLock { $0.append(time + Int64(Double(i) * frame)) }
            }
            wasHigh = isHigh
        }
        guard isChecking.load(ordering: .relaxed) else { return }
        var wrong = 0
        for channel in 0..<channels {
            for i in 0..<frames where abs(inputs[i * channels + channel] - expected(channel)) > 1e-4 {
                wrong += 1
            }
        }
        checked.add(frames, ordering: .relaxed)
        if wrong > 0 { self.wrong.add(wrong, ordering: .relaxed) }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }

    /// What is at the inputs right now.
    func inputs(_ count: Int) -> [Float] {
        (0..<count).map { Float(bitPattern: heard[$0].load(ordering: .relaxed)) }
    }

    /// Looks at every single sample for so many seconds. `true`: all of them were as expected.
    func isRight(for seconds: Double) -> Bool {
        startChecking()
        usleep(UInt32(seconds * 1e6))
        let (wrong, frames) = endChecking()
        return wrong == 0 && frames > Int(seconds * 40_000)
    }

    func startChecking() {
        wrong.store(0, ordering: .relaxed)
        checked.store(0, ordering: .relaxed)
        isChecking.store(true, ordering: .relaxed)
    }

    /// So many samples were not as expected, and so many frames it has looked at.
    func endChecking() -> (wrong: Int, frames: Int) {
        isChecking.store(false, ordering: .relaxed)
        return (wrong.load(ordering: .relaxed), checked.load(ordering: .relaxed))
    }

    var largestStep: Float { Float(bitPattern: step.load(ordering: .relaxed)) }
    var loudest: Float { Float(bitPattern: loud.load(ordering: .relaxed)) }
    func forgetSteps() {
        step.store(0, ordering: .relaxed)
        loud.store(0, ordering: .relaxed)
    }

    func takeSteps() -> [Int64] {
        steps.withLock { steps in
            defer { steps = [] }
            return steps
        }
    }
}
