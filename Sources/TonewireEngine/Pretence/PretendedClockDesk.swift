// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Synchronization
import TonewireCore

/// Clocks that do not exist.
public final class PretendedClockDesk: ClockDesk, EngineClocks {
    struct Content {
        var devices = [SoundDevice(id: "two", name: "Audio interface")]
        var followed: String?
        /// `nil`: we are in none.
        var network: String? = "stage"
        var networks: Set<String> = []
        var canBeRemembered = true
        /// Another device in the network gives the clock.
        var hasOther = true
        var wasRefused = false

        // What the engine does with it.
        var interfaces: [String?] = []
        var wakings = 0
        var lead: CardSteering.Source?
    }

    private let content = Mutex(Content())

    public init() {}

    var now: Content { content.withLock(\.self) }
    func change(_ change: (inout Content) -> Void) { content.withLock { change(&$0) } }

    /// The other clock of the network has gone.
    public func loseOther() { change { $0.hasOther = false } }

    public var devices: [SoundDevice] { now.devices }
    public var followed: String? { now.followed }
    public func follow(_ id: String?) { change { $0.followed = id } }

    public var isGiving: Bool { now.isGiving }
    public func give(_ isOn: Bool, on _: String) {
        change { content in
            content.wasRefused = isOn && content.network == nil
            guard let network = content.network else { return }
            if isOn { content.networks.insert(network) } else { content.networks.remove(network) }
        }
    }
    public func takeRefusal() -> Bool {
        content.withLock { content in
            defer { content.wasRefused = false }
            return content.wasRefused
        }
    }
    public var canBeRemembered: Bool { now.canBeRemembered }
    public var networks: Set<String> { now.networks }

    public var status: ClockStatus {
        let now = now
        let isThere = now.devices.contains { $0.id == now.followed }
        return ClockStatus(
            source: now.hasOther ? .network : isThere ? .device : .computer,
            device: now.followed == nil ? .none : isThere ? .fine : .missing,
            giving: !now.isGiving ? .off : now.hasOther ? .notNeeded : .giving)
    }

    func use(_ interface: String?) { change { $0.interfaces.append(interface) } }
    func work(at _: Int64) {}
    func wakeUp() { change { $0.wakings += 1 } }
    func lead(at _: Int64) -> CardSteering.Source? { now.lead }
}

extension PretendedClockDesk.Content {
    var isGiving: Bool { network.map(networks.contains) ?? false }
}
#endif
