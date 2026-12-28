// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// The clocks at one network interface: the one of the network, and the one that we can give. `NetworkRoom`
/// is the real one.
protocol ClockRoom: Sendable {
    func start()
    /// Takes up to a fifth of a second. After that nothing goes out any more.
    func stop()
    func wakeUp()
    var clock: NetworkClock.Status { get }
    func reading(at now: Int64) -> ClockEstimator.Clock?

    var leader: NetworkClockLeader.Status { get }
    func turnOn() -> Bool
    func turnOff()
    var networks: Set<String> { get }
    var canBeRemembered: Bool { get }
}

struct NetworkRoom: ClockRoom {
    let network: NetworkClock
    private let own: NetworkClockLeader

    init(_ interface: String, _ networks: Set<String>, _ pace: any PaceSource) {
        network = NetworkClock(interface: interface)
        own = NetworkClockLeader(interface: interface, networks: networks, pace: pace)
    }

    func start() {
        network.start()
        own.start()
    }

    func stop() {
        own.stop()
        network.stop()
    }

    func wakeUp() { network.start() }
    var clock: NetworkClock.Status { network.status }
    func reading(at now: Int64) -> ClockEstimator.Clock? { network.clock(at: now) }

    var leader: NetworkClockLeader.Status { own.status }
    func turnOn() -> Bool { own.turnOn() }
    func turnOff() { own.turnOff() }
    var networks: Set<String> { own.networks }
    var canBeRemembered: Bool { own.canBeRemembered }
}

/// All clocks of the app. The window decides with it, and the engine says where they are needed.
public final class SystemClocks: ClockDesk, EngineClocks {
    private struct Content {
        var interface: String?
        /// `nil`: nobody needs a clock, or it is only just changing.
        var room: (any ClockRoom)?
        /// As long as there is no room.
        var networks: Set<String>
        var wish: Wish?
        var wasRefused = false
    }

    private struct Wish {
        var isOn: Bool
        var interface: String
        /// `nil`: nobody has tried it yet.
        var until: Int64?
    }

    /// The engine changes to another interface in a moment, and then it is soon known in which network we
    /// are. If it takes longer, it must not be turned on later in just any network.
    private static let patience = 5 * FrameTime.second

    let device: AudioDeviceClock
    private let list: DeviceList
    private let open: @Sendable (_ interface: String, _ networks: Set<String>) -> any ClockRoom
    private let content: Mutex<Content>

    /// Opens nothing and sends nothing until the engine is set up.
    ///
    /// - Parameters:
    ///   - device: The one that was chosen the last time. `nil`: none.
    ///   - networks: What `networks` was the last time. Empty: it is off everywhere.
    public convenience init(device: String? = nil, networks: Set<String> = []) {
        let device = AudioDeviceClock(uid: device)
        self.init(device, DeviceList { AudioDeviceClock.devices }, networks) { interface, networks in
            NetworkRoom(interface, networks, device)
        }
    }

    /// Only tests give anything else.
    init(
        _ device: AudioDeviceClock, _ list: DeviceList, _ networks: Set<String>,
        _ open: @escaping @Sendable (_ interface: String, _ networks: Set<String>) -> any ClockRoom
    ) {
        (self.device, self.list, self.open) = (device, list, open)
        content = Mutex(Content(networks: networks))
    }

    // MARK: - For the window. None of this ever waits.

    public var devices: [SoundDevice] { list.devices }
    public var followed: String? { device.chosen }
    public func follow(_ id: String?) { if id != device.chosen { device.choose(id) } }

    public var isGiving: Bool {
        switch content.withLock(\.room)?.leader {
        case nil, .off, .problem(.noInterface), .problem(.noAddress), .problem(.wiFi): false
        default: true
        }
    }

    public func give(_ isOn: Bool, on interface: String) {
        content.withLock { ($0.wish, $0.wasRefused) = (Wish(isOn: isOn, interface: interface), false) }
    }

    public func takeRefusal() -> Bool {
        content.withLock { content in
            defer { content.wasRefused = false }
            return content.wasRefused
        }
    }

    public var canBeRemembered: Bool { content.withLock(\.room)?.canBeRemembered ?? true }

    public var networks: Set<String> {
        let (room, stored) = content.withLock { ($0.room, $0.networks) }
        return room?.networks ?? stored
    }

    public var status: ClockStatus {
        let (room, device) = (content.withLock(\.room), device.status)
        let source: ClockStatus.Source = switch pace(room, device) {
        case .network: .network
        case .device: .device
        case .computer: .computer
        }
        let state: ClockStatus.Device = switch device {
        case .off: .none
        case .missing: .missing
        case .measuring, .following: .fine
        case .problem(let number): .failed(number)
        }
        let giving: ClockStatus.Giving = switch room?.leader {
        case nil, .off: .off
        case .listening: .listening
        case .leading: .giving
        case .following: .notNeeded
        case .problem: .impossible
        }
        return ClockStatus(source: source, device: state, giving: giving)
    }

    private func pace(_ room: (any ClockRoom)?, _ device: AudioDeviceClock.Status) -> CurrentPace {
        CurrentPace(clock: room?.clock ?? .searching, leader: room?.leader ?? .off, device: device)
    }

    // MARK: - For the engine

    /// What a sender at this interface should follow.
    func networkClock(at interface: String) -> NetworkClock {
        let room = content.withLock { $0.interface == interface ? $0.room : nil }
        // The other one never starts, so it is as if there were none.
        return (room as? NetworkRoom)?.network ?? NetworkClock(interface: interface)
    }

    func use(_ interface: String?) {
        let old = content.withLock { content -> (any ClockRoom)? in
            guard interface != content.interface else { return nil }
            defer { content.room = nil }
            content.networks = content.room?.networks ?? content.networks
            content.interface = interface
            return content.room
        }
        // Not inside: that takes a moment, and the window should not have to wait.
        old?.stop()
        guard let interface else { return device.stop() }
        let networks = content.withLock { $0.room == nil ? $0.networks : nil }
        guard let networks else { return }
        let new = open(interface, networks)
        new.start()
        device.start()
        content.withLock { $0.room = new }
    }

    func work(at now: Int64) {
        content.withLock { content in
            guard let wish = content.wish else { return }
            let until = wish.until ?? now + Self.patience
            content.wish?.until = until
            if wish.interface == content.interface, let room = content.room {
                if !wish.isOn { room.turnOff() }
                if !wish.isOn || room.turnOn() { return content.wish = nil }
            }
            guard now >= until else { return }
            (content.wish, content.wasRefused) = (nil, wish.isOn)
        }
    }

    func wakeUp() { content.withLock(\.room)?.wakeUp() }

    func lead(at now: Int64) -> CardSteering.Source? {
        let room = content.withLock(\.room)
        switch pace(room, device.status) {
        case .network(let name):
            guard let clock = room?.reading(at: now) else { return CardSteering.Source.none }
            return .network(name, clock)
        case .device: return device.speed.map(CardSteering.Source.speed)
        case .computer:
            // Our streams go on at the last speed of the network, so the card does too.
            if case .lost = room?.clock { return CardSteering.Source.none }
            return nil
        }
    }
}
