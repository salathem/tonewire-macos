// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireNet

/// Where the streams go out, on one network interface. `NetworkOutlet` is the real one.
public protocol StreamOutlet: Sendable {
    /// `false`: there are already too many.
    @discardableResult func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool
    /// Fades out and says goodbye. Returns at once.
    func stop()
    /// The computer was asleep. What the network clock said before that is worth nothing any more.
    func wakeUp()
    var status: [UInt64: SendingStatus] { get }
}

/// A sender that follows the clock of its network. It keeps trying by itself, whatever happens to the
/// network.
final class NetworkOutlet: StreamOutlet {
    private let clock: NetworkClock
    private let sender: StreamSender

    init(interface: String) {
        clock = NetworkClock(interface: interface)
        sender = StreamSender(interface: interface, clock: clock)
        clock.start()
    }

    func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
        sender.begin(stream, from: source)
    }

    func stop() {
        sender.stop()
        clock.stop()
    }

    func wakeUp() { clock.start() }
    var status: [UInt64: SendingStatus] { sender.status }
}
