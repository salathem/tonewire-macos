// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore
@testable import TonewireNet

/// What a test pretends about the cable and the clock. Nobody can unplug a loopback interface.
final class Pretence: Sendable {
    private let place = Mutex(NetworkPlace.now(Loopback.interface))
    private let ahead = Atomic<Int64>(0)
    private let looks = Atomic(0)
    private let allowed = Atomic(Int.max)

    /// How often somebody has looked, or has at least begun to.
    var lookCount: Int { looks.load(ordering: .relaxed) }

    func look(_: String) -> NetworkPlace? {
        let number = looks.add(1, ordering: .relaxed).newValue
        while number > allowed.load(ordering: .relaxed) { usleep(1000) }
        return place.withLock(\.self)
    }

    /// Everybody who looks more often waits until he may. Like a network card that takes its time.
    func allowLooks(_ count: Int) { allowed.store(count, ordering: .relaxed) }

    /// The interface is still there, but it has no address any more.
    func unplugCable() { place.withLock { $0 = $0.map { NetworkPlace(interface: $0.interface, address: nil) } } }
    /// The interface itself is gone.
    func unplugAdapter() { place.withLock { $0 = nil } }
    func plugIn() { place.withLock { $0 = NetworkPlace.now(Loopback.interface) } }

    /// The real time, and what was skipped.
    var now: Int64 { HostClock.now + ahead.load(ordering: .relaxed) }
    func skip(_ seconds: Double) { ahead.add(Int64(seconds * 1e9), ordering: .relaxed) }
}

/// Descriptors that behave like a broken socket.
enum BrokenSocket {
    /// Always ready to be read, but it is no socket at all: every attempt fails.
    static func new() -> Int32 {
        var ends: [Int32] = [0, 0]
        precondition(pipe(&ends) == 0)
        precondition(write(ends[1], "x", 1) == 1)
        close(ends[1])
        return ends[0]
    }

    /// Fine until `breakIt` is called. After that it is always ready, and gives nothing.
    static func breakingLater() -> (descriptor: Int32, breakIt: @Sendable () -> Void) {
        let door = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(door) }
        var place = Loopback.socketAddress(Loopback.address, 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ours = socket(AF_INET, SOCK_STREAM, 0)
        withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                precondition(bind(door, $0, length) == 0 && listen(door, 1) == 0)
                precondition(getsockname(door, $0, &length) == 0 && connect(ours, $0, length) == 0)
            }
        }
        let other = accept(door, nil, nil)
        precondition(other >= 0 && fcntl(ours, F_SETFL, O_NONBLOCK) == 0)
        return (ours, {
            // Without lingering the other end does not say goodbye, it just breaks off.
            var now = linger(l_onoff: 1, l_linger: 0)
            setsockopt(other, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
            close(other)
        })
    }
}
