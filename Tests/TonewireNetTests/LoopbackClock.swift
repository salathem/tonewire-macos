// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// Devices that would like to be the clock of a network. Only on the loopback interface, with a reach of
/// zero, and never on the real ports 319 and 320: `LoopbackPost` ends the program otherwise.
final class LoopbackClocks: Sendable {
    struct Device: Sendable {
        var clock: TestClock
        /// What it shows, in nanoseconds, when the clock of this computer shows zero.
        var ahead: Int64
        var ppm = 0.0
        var isOn = true

        init(_ number: UInt64, ahead: Int64, isOn: Bool = true) {
            clock = TestClock(identity: TestClock.identity + number)
            // Twice per second, so that nobody has to wait for long.
            clock.announcePower = -1
            (self.ahead, self.isOn) = (ahead, isOn)
        }

        /// What it shows at this time of our own clock.
        func time(at host: Int64) -> Int64 { ahead + host + Int64((Double(host) * ppm / 1e6).rounded()) }
    }

    static let group = Loopback.group(129)
    private let group: String
    let ports = [Loopback.freePort(), Loopback.freePort()]
    private let devices: Mutex<[Device]>
    private let isClosing = Atomic(false)

    /// With another `group` if it matters who belongs to it: now and then, macOS keeps a group after the last
    /// one has left, even after the whole program has ended.
    init(_ devices: [Device], group: String = LoopbackClocks.group) {
        self.devices = Mutex(devices)
        self.group = group
        run("Clocks") { self.send() }
    }

    func stop() { isClosing.store(true, ordering: .relaxed) }
    func change(_ number: Int, _ change: @Sendable (inout Device) -> Void) {
        devices.withLock { change(&$0[number]) }
    }
    subscript(_ number: Int) -> Device { devices.withLock { $0[number] } }

    func name(_ number: Int) -> PTPClock {
        let device = self[number]
        return PTPClock(identity: device.clock.grandmaster.identity, domain: device.clock.domain)!
    }

    /// Follows them, as a program would.
    func follower(
        look: @escaping Reception.Look = NetworkPlace.now,
        change: (inout NetworkClock.Source) -> Void = { _ in }
    ) -> NetworkClock {
        var source = NetworkClock.Source(
            interface: Loopback.interface, group: address(group), ports: ports, look: look)
        change(&source)
        return NetworkClock(source)
    }

    /// How many milliseconds later than its timestamps say a packet came.
    func lateness(_ heard: Eavesdropper.Heard, _ number: Int = 0) -> Double? {
        guard let packet = heard.packet else { return nil }
        let (frame, since) = FrameTime.frame(at: self[number].time(at: heard.arrival))
        return Double(Int32(bitPattern: frame &- packet.timestamp &- 48)) / 48 + since / 1e6
    }

    private func send() {
        let post = LoopbackPost()
        let (event, general) = (post.target(group, ports[0]), post.target(group, ports[1]))
        var (sequence, next) = (UInt16(65_500), HostClock.now)
        while !isClosing.load(ordering: .relaxed) {
            sequence &+= 1
            for device in devices.withLock({ $0.map(\.self) }) where device.isOn {
                if sequence % 4 == 0 { general.send(device.clock.announce(sequence)) }
                let time = device.time(at: HostClock.now)
                event.send(device.clock.sync(sequence, sent: time))
                if device.clock.isTwoStep { general.send(device.clock.followUp(sequence, sent: time)) }
            }
            next += FrameTime.second / 8
            mach_wait_until(HostClock.ticks(at: next))
        }
    }
}
