// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// **The only way for a test to get anything that sends a network clock.** Another test looks into the source
/// to make sure.
///
/// A clock in a real network could stop the sound of a whole hall. So this ends the program, before any
/// socket is open, unless the interface really is the loopback, the reach is zero and the ports are not those
/// of real clocks.
enum LoopbackLeader {
    static func new(
        _ number: UInt64, _ ports: [UInt16], _ pretence: LeaderPretence = LeaderPretence(),
        isOn: Bool = false, listenFor seconds: Double = 0.5,
        change: (inout NetworkClockLeader.Setup) -> Void = { _ in }
    ) -> NetworkClockLeader {
        Loopback.mustBeLoopback(Loopback.interface)
        var setup = NetworkClockLeader.Setup(
            interface: Loopback.interface, permit: pretence.permit.permit,
            group: address(LoopbackClocks.group), ports: ports, reach: 0,
            listenFor: Int64(seconds * 1e9), listenLonger: 0, introduceFor: Int64(0.3 * 1e9),
            identity: TestClock.identity + number, look: pretence.look, slept: pretence.slept,
            timeOfDay: pretence.timeOfDay)
        change(&setup)
        pretence.permit.allow(sound: false, clock: isOn)
        precondition(
            setup.interface == Loopback.interface && setup.reach == 0
                && setup.ports.allSatisfy { !Loopback.forbiddenPorts.contains($0) },
            "That would go into the network")
        return NetworkClockLeader(setup)
    }
}

/// What a test pretends to a leader about the network and the computer. The interface is always the loopback.
final class LeaderPretence: Sendable {
    let permit = TestPermit(sound: false, clock: false)
    private struct Content {
        var place: SendPlace? = LeaderPretence.here
        var slept: Int64 = 0
        var timeOfDay: Int64 = 1_798_761_600 * FrameTime.second
        var timesAsked = 0
    }
    private static let here = SendPlace(
        interface: if_nametoindex(Loopback.interface), address: Loopback.address, hardwareAddress: nil)
    private let content = Mutex(Content())

    @Sendable func look(_: String) -> SendPlace? { content.withLock(\.place) }
    @Sendable func slept() -> Int64 { content.withLock(\.slept) }
    @Sendable func timeOfDay() -> Int64 {
        content.withLock {
            $0.timesAsked += 1
            return $0.timeOfDay
        }
    }

    /// How often somebody has asked for the time of day.
    var timesAsked: Int { content.withLock(\.timesAsked) }

    func unplugAdapter() { content.withLock { $0.place = nil } }
    func plugIn() { content.withLock { $0.place = Self.here } }
    func sleep(_ seconds: Double) { content.withLock { $0.slept += Int64(seconds * 1e9) } }
    func setTimeOfDay(_ seconds: Int64) { content.withLock { $0.timeOfDay = seconds * FrameTime.second } }
}

/// The time that a leader really keeps. Its messages alone cannot show whether they are right: whoever
/// listens believes them, and is then wrong by just as much.
final class TrueTime: Sendable {
    private let notes = Mutex<[(host: Int64, time: LeaderTime)]>([])

    /// Give this to the leader as `showTime`.
    @Sendable func note(_ time: LeaderTime) { notes.withLock { $0.append((HostClock.now, time)) } }

    /// What it showed at this time of our own clock. `nil`: it did not lead then.
    func shown(at host: Int64) -> Int64? {
        let note = notes.withLock { $0.min { abs($0.host - host) < abs($1.host - host) } }
        return note.flatMap { abs($0.host - host) < FrameTime.second / 2 ? $0.time.time(at: host) : nil }
    }

    /// When it showed this, on our own clock.
    func host(showing shown: Int64) -> Int64? {
        let all = notes.withLock { $0.map { note in
            (host: note.host, shown: note.time.time(at: note.host), speed: note.time.speed)
        } }
        guard let note = all.min(by: { abs($0.shown - shown) < abs($1.shown - shown) }),
              abs(note.shown - shown) < FrameTime.second / 2
        else { return nil }
        return note.host + Int64((Double(shown - note.shown) / (1 + note.speed)).rounded())
    }
}

/// Everything that goes to the two ports of a network clock.
final class ClockEavesdropper: Sendable {
    private let events, general: Eavesdropper

    init(_ ports: [UInt16]) {
        (events, general) = (
            Eavesdropper(LoopbackClocks.group, ports[0]), Eavesdropper(LoopbackClocks.group, ports[1]))
    }

    func stop() {
        events.stop()
        general.stop()
    }
    func forget() {
        events.forget()
        general.forget()
    }

    /// In the order in which it came, and by which clock it was sent.
    func all(from number: UInt64? = nil) -> [(heard: Eavesdropper.Heard, message: PTPMessage)] {
        (events.all + general.all).sorted { $0.arrival < $1.arrival }.compactMap { heard in
            heard.bytes.withUnsafeBytes { PTPMessage($0) }.map { (heard, $0) }
        }.filter { one in number.map { one.message.sender.clock == TestClock.identity + $0 } ?? true }
    }

    /// Only those that give the time.
    func times(from number: UInt64) -> [Int64] {
        all(from: number).compactMap { heard, message in
            if case .sync = message.content { heard.arrival } else { nil }
        }
    }

    var others: [[UInt8]] { general.all.map(\.bytes).filter { $0.withUnsafeBytes { PTPMessage($0) } == nil } }
}
