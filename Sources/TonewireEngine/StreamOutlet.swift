// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireCore
import TonewireNet

/// Where the streams go out, on one network interface. `NetworkOutlet` is the real one.
public protocol StreamOutlet: Sendable {
    /// `false`: there are already too many.
    @discardableResult func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool
    /// Fades out and says goodbye. Returns at once.
    func stop()
    var status: [UInt64: SendingStatus] { get }
}

/// A sender that follows the clock of its network, or the device that somebody has chosen. It keeps trying by
/// itself, whatever happens to the network.
struct NetworkOutlet: StreamOutlet {
    private let sender: StreamSender

    init(interface: String, _ desk: SystemDesk) {
        let watch = desk.watch(at: interface)
        sender = StreamSender(
            interface: interface, permit: watch.permit, clock: watch.clock, pace: desk.device)
    }

    func begin(_ stream: OwnStream, from source: any BlockSource) -> Bool {
        sender.begin(stream, from: source)
    }

    func stop() { sender.stop() }
    var status: [UInt64: SendingStatus] { sender.status }
}

/// Where streams come in, on one network interface. `NetworkInlet` is the real one.
public protocol StreamInlet: Sendable {
    /// These from now on. Those that stay the same are not interrupted.
    func want(_ streams: [WantedStream])
    /// By timeline: how long the streams on it wait for each other. That interrupts nobody.
    func set(_ timings: [Receiver.Timing])
    func stop()
    /// By slot.
    var status: [Int: ReceptionStatus] { get }
    /// The highest level that has arrived since somebody last asked. 1 is full level.
    func takePeak(of channel: NetworkChannel) -> Float
}

/// A receiver that brings everything to the `StreamInputs`. It keeps trying by itself too.
struct NetworkInlet: StreamInlet {
    private let receiver: StreamReceiver
    private let fromNetwork: StreamInputs

    /// `sink`: brings everything to `fromNetwork`, perhaps with somebody who listens in between.
    init(interface: String, into fromNetwork: StreamInputs, through sink: any BlockSink) {
        self.fromNetwork = fromNetwork
        receiver = StreamReceiver(interface: interface, sink: sink)
        receiver.start()
    }

    func want(_ streams: [WantedStream]) { receiver.want(streams) }
    func set(_ timings: [Receiver.Timing]) { receiver.set(timings) }
    func stop() { receiver.stop() }
    var status: [Int: ReceptionStatus] { receiver.status }
    func takePeak(of channel: NetworkChannel) -> Float { fromNetwork.takePeak(of: channel) }
}

/// What is being announced on one network interface. `NetworkSearch` is the real one.
public protocol StreamSearch: Sendable {
    func stop()
    var report: StreamFinder.Report { get }
}

struct NetworkSearch: StreamSearch {
    private let finder: StreamFinder

    /// `finder`: only tests have another one.
    init(_ finder: StreamFinder) {
        self.finder = finder
        finder.start { _ in }
    }

    init(interface: String) { self.init(StreamFinder(interface: interface)) }

    func stop() { finder.stop() }
    var report: StreamFinder.Report { finder.current }
}
