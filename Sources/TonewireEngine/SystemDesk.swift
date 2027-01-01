// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Dispatch
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// Everything about the network at one interface: in which one we are, what may go out there, its clock and
/// the one that we can give. `NetworkRoom` is the real one.
protocol Room: Sendable {
    /// `changed` is called on any thread whenever `place` or `networks` are different.
    func start(_ changed: @escaping @Sendable () -> Void)
    /// Takes up to a fifth of a second. After that nothing goes out any more.
    func stop()

    var place: NetworkWatch.Status { get }
    /// For the next program, if this one is about to end, see `NetworkWatch.left`.
    var left: LeftPlace? { get }
    /// Since when the cable is in without any address of ours, on the `HostClock`. `nil`: there is one.
    var withoutAddressSince: Int64? { get }
    var networks: [KnownNetwork] { get }
    func wantToSend(_ yes: Bool)
    func askFirst(_ yes: Bool)
    func answer(sends: Bool) -> Bool
    func giveClock(_ yes: Bool) -> Bool
    func replace(_ networks: [KnownNetwork])

    var address: UInt32? { get }
    var clock: NetworkClock.Status { get }
    var clockHeard: Int64? { get }
    func reopenClock()
    func reading(at now: Int64) -> ClockEstimator.Clock?
    var leader: NetworkClockLeader.Status { get }
}

struct NetworkRoom: Room {
    let watch: NetworkWatch
    /// `nil`: only in tests. Then nobody can give the clock.
    private var own: NetworkClockLeader?

    /// Only for tests.
    init(watch: NetworkWatch) { self.watch = watch }

    init(_ interface: String, _ networks: [KnownNetwork], _ pace: any PaceSource, _ left: LeftPlace?) {
        // Until the engine has said something else, nobody wants to send.
        watch = NetworkWatch(interface: interface, networks: networks, wantsToSend: false, left: left)
        own = NetworkClockLeader(interface: interface, permit: watch.permit, pace: pace)
    }

    func start(_ changed: @escaping @Sendable () -> Void) {
        watch.start(changed)
        own?.start()
    }

    func stop() {
        watch.stop()
        own?.stop()
    }

    var place: NetworkWatch.Status { watch.status }
    var left: LeftPlace? { watch.left }
    var withoutAddressSince: Int64? { watch.withoutAddressSince }
    var networks: [KnownNetwork] { watch.networks }
    func wantToSend(_ yes: Bool) { if watch.wantsToSend != yes { watch.wantsToSend = yes } }
    func askFirst(_ yes: Bool) { if watch.asksFirst != yes { watch.asksFirst = yes } }
    func answer(sends: Bool) -> Bool { watch.answer(sends: sends) }
    func giveClock(_ yes: Bool) -> Bool { watch.giveClock(yes) }
    func replace(_ networks: [KnownNetwork]) { watch.replace(networks) }

    var address: UInt32? { watch.address }
    var clock: NetworkClock.Status { watch.clock.status }
    var clockHeard: Int64? { watch.clock.lastHeard }
    func reopenClock() { watch.reopenClock() }
    func reading(at now: Int64) -> ClockEstimator.Clock? { watch.clock.clock(at: now) }
    var leader: NetworkClockLeader.Status { own?.status ?? .off }
}

/// The real desk. The window decides with it, and the engine says where it is needed.
public final class SystemDesk: ClockDesk, NetworkDesk, EngineDesk {
    private struct Content {
        var interface: String?
        /// `nil`: nobody needs one, or it is only just changing.
        var room: (any Room)?
        /// As long as there is no room.
        var networks: [KnownNetwork]
        var wantsToSend = false
        var asksFirst = true
        var giving: Giving?
        var approval: Wish?
        var wasRefused = false
        var hasStoreFailed = false
        var changed: @Sendable () -> Void = {}
    }

    /// To send, see `Approval`.
    private struct Wish: Equatable {
        var kind: Approval
        var interface: String
        /// `nil`: nobody has looked yet.
        var since: Int64?
    }

    private struct Giving: Equatable {
        var isOn: Bool
        var interface: String
        /// `nil`: nobody has tried it yet.
        var until: Int64?
    }

    /// The engine changes to another interface in a moment, and then it is soon known in which network we
    /// are. If it takes longer, the clock must not be turned on later in just any network.
    private static let patience = 5 * FrameTime.second
    /// So long it can take until it is certain that a router does not answer. An approval waits for that, but
    /// for no other network.
    private static let longestRecognition = 65 * FrameTime.second

    /// Usually a router gives an address within five seconds.
    private static let addressPatience = 15 * FrameTime.second

    let device: AudioDeviceClock
    private let list: DeviceList
    private let open: @Sendable (_ interface: String, _ networks: [KnownNetwork]) -> any Room
    private let store: @Sendable ([KnownNetwork]) throws -> Void
    private let content: Mutex<Content>
    /// Only here something is written, one after the other.
    private let queue = DispatchQueue(label: "org.tonewire.networks", qos: .utility)

    /// Opens nothing and sends nothing until the engine is set up.
    ///
    /// - Parameters:
    ///   - device: The one that was chosen the last time. `nil`: none.
    ///   - networks: What was stored the last time. Empty: nothing is allowed anywhere.
    ///   - asksFirst: `false` only if somebody has chosen that on this computer.
    ///   - left: Where the program before this one was when it ended.
    ///   - store: Called on another thread whenever they have changed.
    public convenience init(
        device: String? = nil, networks: [KnownNetwork] = [], asksFirst: Bool = true,
        left: LeftPlace? = nil, store: @escaping @Sendable ([KnownNetwork]) throws -> Void
    ) {
        let device = AudioDeviceClock(uid: device)
        // It only counts for the first room. Whoever comes back to the same interface later begins anew.
        let once = Mutex(left)
        self.init(device, DeviceList { AudioDeviceClock.devices }, networks, store) { interface, networks in
            let left = once.withLock { left in
                defer { left = nil }
                return left
            }
            return NetworkRoom(interface, networks, device, left)
        }
        self.asksFirst = asksFirst
    }

    /// Only tests give anything else.
    init(
        _ device: AudioDeviceClock, _ list: DeviceList, _ networks: [KnownNetwork],
        _ store: @escaping @Sendable ([KnownNetwork]) throws -> Void,
        _ open: @escaping @Sendable (_ interface: String, _ networks: [KnownNetwork]) -> any Room
    ) {
        (self.device, self.list, self.store, self.open) = (device, list, store, open)
        content = Mutex(Content(networks: networks))
    }

    private var room: (any Room)? { content.withLock(\.room) }

    // MARK: - For the window: the network. None of this ever waits.

    public var place: NetworkWatch.Status? { room?.place }
    public var left: LeftPlace? { room?.left }

    public var networks: [KnownNetwork] {
        let (room, stored) = content.withLock { ($0.room, $0.networks) }
        return room?.networks ?? stored
    }

    @discardableResult public func answer(sends: Bool) -> Bool {
        // Whatever somebody has said before in the settings, this is newer.
        content.withLock { $0.approval = nil }
        return room?.answer(sends: sends) ?? false
    }

    public func approve(_ approval: Approval, on interface: String) {
        content.withLock { $0.approval = Wish(kind: approval, interface: interface) }
    }

    public func replace(_ networks: [KnownNetwork]) {
        let room = content.withLock { content in
            content.approval = nil
            if content.room == nil { content.networks = networks }
            return content.room
        }
        if let room { room.replace(networks) } else { save(networks) }
    }

    public var asksFirst: Bool {
        get { content.withLock(\.asksFirst) }
        set {
            let room = content.withLock { content in
                content.asksFirst = newValue
                return content.room
            }
            room?.askFirst(newValue)
        }
    }

    public func takeStoreFailure() -> Bool {
        content.withLock { content in
            defer { content.hasStoreFailed = false }
            return content.hasStoreFailed
        }
    }

    private func save(_ networks: [KnownNetwork]) {
        queue.async { [self] in
            do { try store(networks) } catch { content.withLock { $0.hasStoreFailed = true } }
        }
    }

    // MARK: - For the window: the clock

    public var devices: [SoundDevice] { list.devices }
    public var followed: String? { device.chosen }
    public func follow(_ id: String?) { if id != device.chosen { device.choose(id) } }

    public var isGiving: Bool { here?.givesClock ?? false }

    private var here: KnownNetwork? {
        switch room?.place {
        case .asking(let network), .allowed(let network), .refused(let network): network
        default: nil
        }
    }

    public func give(_ isOn: Bool, on interface: String) {
        content.withLock { ($0.giving, $0.wasRefused) = (Giving(isOn: isOn, interface: interface), false) }
    }

    public func takeRefusal() -> Bool {
        content.withLock { content in
            defer { content.wasRefused = false }
            return content.wasRefused
        }
    }

    public var status: ClockStatus {
        let (room, device) = (room, device.status)
        let source: ClockStatus.Source = switch pace(room, device) {
        case .network: .network
        case .device: .device
        case .computer: .computer
        }
        let state: ClockStatus.Device = switch device {
        case .off: .none
        case .missing: .missing
        case .measuring: .measuring
        case .following: .fine
        case .problem(let number): .failed(number)
        }
        let giving: ClockStatus.Giving = switch room?.leader {
        // Somebody has turned it on, but nobody has allowed yet that anything goes out here.
        case nil, .off: isGiving ? .impossible : .off
        case .listening: .listening
        case .leading: .giving
        case .following: .notNeeded
        case .problem: .impossible
        }
        return ClockStatus(
            source: source, device: state, giving: giving, isBlocked: room?.clock == .problem(.portTaken))
    }

    private func pace(_ room: (any Room)?, _ device: AudioDeviceClock.Status) -> CurrentPace {
        CurrentPace(clock: room?.clock ?? .searching, leader: room?.leader ?? .off, device: device)
    }

    // MARK: - For the engine

    /// What a sender at this interface needs. Without the right room it never sends anything, because nobody
    /// ever opens the permit of a watch that does not run.
    func watch(at interface: String) -> NetworkWatch {
        let room = content.withLock { $0.interface == interface ? $0.room : nil }
        return (room as? NetworkRoom)?.watch
            ?? NetworkWatch(interface: interface, networks: [], wantsToSend: false)
    }

    func watch(_ changed: @escaping @Sendable () -> Void) { content.withLock { $0.changed = changed } }

    func use(_ interface: String?) {
        let old = content.withLock { content -> (any Room)? in
            guard interface != content.interface else { return nil }
            defer { content.room = nil }
            content.networks = content.room?.networks ?? content.networks
            content.interface = interface
            return content.room
        }
        // Not inside: that takes a moment, and the window should not have to wait.
        old?.stop()
        guard let interface else { return device.stop() }
        let known = content.withLock { $0.room == nil ? ($0.networks, $0.wantsToSend, $0.asksFirst) : nil }
        guard let (networks, wantsToSend, asksFirst) = known else { return }
        let new = open(interface, networks)
        new.askFirst(asksFirst)
        new.wantToSend(wantsToSend)
        content.withLock { $0.room = new }
        new.start { [weak self] in self?.noteNetworks(new) }
        device.start()
        // So the list is there when somebody opens the settings for the first time.
        _ = list.devices
    }

    private func noteNetworks(_ room: any Room) {
        let networks = room.networks
        let (isNew, changed) = content.withLock { content in
            defer { content.networks = networks }
            return (content.networks != networks, content.changed)
        }
        if isNew { save(networks) }
        changed()
    }

    func wantToSend(_ yes: Bool) {
        let room = content.withLock { content in
            content.wantsToSend = yes
            return content.room
        }
        room?.wantToSend(yes)
    }

    func work(at now: Int64) {
        workOnApproval(at: now)
        workOnClock(at: now)
    }

    // A room calls back at once when it changes, and `noteNetworks` needs the lock. So none of these may
    // decide anything while it holds the lock.

    /// Somebody has turned the switch for the clock a moment ago.
    private func workOnClock(at now: Int64) {
        let (wish, room) = content.withLock { content -> (Giving?, (any Room)?) in
            guard var giving = content.giving else { return (nil, nil) }
            giving.until = giving.until ?? now + Self.patience
            content.giving = giving
            return (giving, giving.interface == content.interface ? content.room : nil)
        }
        guard let wish, let until = wish.until else { return }
        let isDone = room?.giveClock(wish.isOn) ?? false
        guard isDone || now >= until else { return }
        content.withLock { content in
            // Perhaps somebody has turned it again in the meantime.
            guard content.giving == wish else { return }
            (content.giving, content.wasRefused) = (nil, !isDone && wish.isOn)
        }
    }

    /// Somebody has said «Done» a moment ago. As soon as it is certain where we are, that counts there.
    private func workOnApproval(at now: Int64) {
        let (wish, room) = content.withLock { content -> (Wish?, (any Room)?) in
            guard var wish = content.approval, wish.interface == content.interface else { return (nil, nil) }
            guard let room = content.room else { return (nil, nil) }
            wish.since = wish.since ?? now
            content.approval = wish
            return (wish, room)
        }
        guard let wish, let since = wish.since, let room else { return }
        switch room.place {
        case .recognising:
            if now - since < Self.longestRecognition { return }
        case .nowhere:
            // A watch looks for the first time a moment after it was started. After that there really is no
            // network, and in the next one somebody is asked.
            if now - since < FrameTime.second { return }
        case .asking: _ = room.answer(sends: true)
        case .refused: if wish.kind == .turnedOn { _ = room.answer(sends: true) }
        case .allowed: break
        }
        content.withLock { if $0.approval == wish { $0.approval = nil } }
    }

    var address: UInt32? { room?.address }
    var clock: NetworkClock.Status { room?.clock ?? .searching }
    var clockHeard: Int64? { room?.clockHeard }
    func reopenClock() { room?.reopenClock() }

    func lacksAddress(at now: Int64) -> Bool {
        room?.withoutAddressSince.map { now - $0 >= Self.addressPatience } ?? false
    }

    func lead(at now: Int64) -> CardSteering.Source? {
        let room = room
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
