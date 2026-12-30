// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Synchronization
import TonewireCore
import TonewireNet

/// Networks and clocks that do not exist.
public final class PretendedDesk: ClockDesk, NetworkDesk, EngineDesk {
    struct Content {
        // The network.
        var networks = [PretendedDesk.home]
        /// Which of them this computer is in. `nil`: in none.
        var here: String? = PretendedDesk.home.id
        /// It is not certain yet which one it is.
        var isRecognising = false
        /// Nobody has given this computer an address for long.
        var lacksAddress = false
        /// Somebody has set it up to send, like a real watch learns it.
        var wantsToSend = false
        /// What somebody has said with «Done», and has not come true yet.
        var approval: Approval?
        var asksFirst = true
        var failsToStore = false

        // The clocks.
        var devices = [SoundDevice(id: "two", name: "Audio interface")]
        var followed: String?
        /// Another device in the network gives the clock.
        var hasOther = true
        /// The device was only just chosen.
        var isMeasuring = false
        /// The same, but by itself for so long. In nanoseconds.
        var measuresFor: Int64 = 0
        var measuresSince: Int64 = 0
        var wasRefused = false

        /// Another program has the ports.
        var isBlocked = false
        /// Messages of a clock arrive, but it is not followed until somebody begins anew.
        var isDeaf = false
        var clockOpenings = 0

        // What the engine does with it.
        var interfaces: [String?] = []
        var lead: CardSteering.Source?
        /// What somebody has said, one after the other.
        var answers: [Bool] = []
        var changed: @Sendable () -> Void = {}
    }

    /// Somebody has allowed it there long ago.
    public static let home = KnownNetwork(
        id: "home", hasRouter: true, range: "192.0.2.0/24", lastSeen: 1_798_761_600, sends: true)
    /// Nobody has answered yet in these.
    public static let new = KnownNetwork(
        id: "new", hasRouter: true, range: "198.51.100.0/24", lastSeen: 1_798_761_600)
    public static let withoutRouter = KnownNetwork(
        id: "cable", hasRouter: false, range: "203.0.113.0/24", lastSeen: 1_798_761_600)

    /// Some that somebody has answered long ago.
    public static let many = [
        KnownNetwork(
            id: "a", hasRouter: true, range: "192.0.2.0/25", lastSeen: 1_796_000_000, sends: true,
            givesClock: true),
        KnownNetwork(
            id: "b", hasRouter: false, range: "203.0.113.128/25", lastSeen: 1_790_000_000, sends: false),
        KnownNetwork(id: "c", hasRouter: true, range: "", lastSeen: 0, givesClock: true),
    ]

    private let content = Mutex(Content())

    public init() {}

    var now: Content { content.withLock(\.self) }
    func change(_ change: (inout Content) -> Void) {
        let changed = content.withLock { content in
            change(&content)
            return content.changed
        }
        changed()
    }

    /// The cable is in this network now.
    public func move(to network: KnownNetwork) {
        change { content in
            if !content.networks.contains(where: { $0.id == network.id }) { content.networks.append(network) }
            content.here = network.id
        }
    }

    /// As if nobody had ever answered where this computer is now.
    public func forgetAnswer() {
        change { content in
            guard let i = content.networks.firstIndex(where: { $0.id == content.here }) else { return }
            content.networks[i].sends = nil
        }
    }

    /// This computer has been in many networks.
    public func know(_ networks: [KnownNetwork]) {
        change { content in
            let known = Set(content.networks.map(\.id))
            content.networks += networks.filter { !known.contains($0.id) }
        }
    }

    // MARK: - The network

    public var place: NetworkWatch.Status? { now.place }
    public var networks: [KnownNetwork] { now.networks }
    /// Whether anything may go out.
    var maySend: Bool {
        let now = now
        if case .allowed = now.place { return now.wantsToSend }
        return false
    }

    @discardableResult public func answer(sends: Bool) -> Bool {
        var isDone = false
        change { content in
            content.approval = nil
            content.answers.append(sends)
            isDone = content.answer(sends)
        }
        return isDone
    }

    public func approve(_ approval: Approval, on _: String) { change { $0.approval = approval } }

    public func replace(_ networks: [KnownNetwork]) {
        change { content in
            let here = content.network
            content.networks = networks
            guard let here, !networks.contains(where: { $0.id == here.id }) else { return }
            content.networks.append(KnownNetwork(
                id: here.id, hasRouter: here.hasRouter, range: here.range, lastSeen: here.lastSeen))
        }
    }

    public var asksFirst: Bool {
        get { now.asksFirst }
        set { change { $0.asksFirst = newValue } }
    }

    public func takeStoreFailure() -> Bool {
        content.withLock { content in
            defer { content.failsToStore = false }
            return content.failsToStore
        }
    }

    // MARK: - The clocks

    public var devices: [SoundDevice] { now.devices }
    public var followed: String? { now.followed }
    public func follow(_ id: String?) { change { ($0.followed, $0.measuresSince) = (id, HostClock.now) } }

    public func nameDevice(_ name: String) { change { $0.devices = [SoundDevice(id: "two", name: name)] } }

    /// Like a real device: at first nobody knows how fast it runs.
    public func takesTimeToMeasure() { change { $0.measuresFor = 4 * FrameTime.second } }

    /// The other clock of the network has gone.
    public func loseOther() { change { $0.hasOther = false } }

    /// The cable is in, but nobody has given this computer an address for long.
    public func loseAddress() { change { $0.lacksAddress = true } }

    public var isGiving: Bool { now.network?.givesClock ?? false }
    public func give(_ isOn: Bool, on _: String) {
        change { content in
            let i = content.networks.firstIndex { $0.id == content.network?.id }
            content.wasRefused = isOn && i == nil
            if let i { content.networks[i].givesClock = isOn }
        }
    }
    public func takeRefusal() -> Bool {
        content.withLock { content in
            defer { content.wasRefused = false }
            return content.wasRefused
        }
    }

    public var status: ClockStatus {
        let now = now
        let isThere = now.devices.contains { $0.id == now.followed }
        let isGiving = now.network?.givesClock ?? false
        let isMeasuring = now.isMeasuring || HostClock.now - now.measuresSince < now.measuresFor
        // Whoever sends must have allowed that first.
        let mayGive = !now.wantsToSend || now.network?.sends == true
        return ClockStatus(
            source: now.hasOther && !now.isBlocked ? .network : isThere && !isMeasuring ? .device : .computer,
            device: now.followed == nil ? .none : !isThere ? .missing : isMeasuring ? .measuring : .fine,
            giving: !isGiving ? .off : !mayGive ? .impossible : now.hasOther ? .notNeeded : .giving,
            isBlocked: now.isBlocked)
    }

    // MARK: - For the engine

    func watch(_ changed: @escaping @Sendable () -> Void) { content.withLock { $0.changed = changed } }
    func use(_ interface: String?) { change { $0.interfaces.append(interface) } }
    func wantToSend(_ yes: Bool) { change { $0.wantsToSend = yes } }
    func work(at _: Int64) {
        content.withLock { content in
            guard let approval = content.approval, !content.isRecognising else { return }
            content.approval = nil
            if content.network?.sends == nil || approval == .turnedOn { _ = content.answer(true) }
        }
    }
    func lacksAddress(at _: Int64) -> Bool { now.lacksAddress }
    func lead(at _: Int64) -> CardSteering.Source? { now.lead }

    var address: UInt32? { now.network == nil ? nil : 0xC000_020A }
    var clock: NetworkClock.Status {
        let now = now
        return now.isBlocked ? .problem(.portTaken)
            : now.hasOther && !now.isDeaf ? .following(PretendedNetwork.clock) : .searching
    }
    /// The pretended time of a test is not known here.
    var clockHeard: Int64? { now.hasOther && !now.isBlocked ? .max : nil }
    func reopenClock() { content.withLock { ($0.clockOpenings, $0.isDeaf) = ($0.clockOpenings + 1, false) } }

    /// Another program is in the way of the clock.
    public func blockClock() { change { $0.isBlocked = true } }
}

extension PretendedDesk.Content {
    var network: KnownNetwork? { isRecognising || lacksAddress ? nil : networks.first { $0.id == here } }

    var place: NetworkWatch.Status {
        if isRecognising || lacksAddress { return .recognising }
        guard let network else { return .nowhere(.noAddress) }
        return switch network.sends {
        case true?: .allowed(network)
        case false?: .refused(network)
        case nil: asksFirst ? .asking(network) : .allowed(network)
        }
    }

    mutating func answer(_ sends: Bool) -> Bool {
        guard let id = network?.id, let i = networks.firstIndex(where: { $0.id == id }) else { return false }
        networks[i].sends = sends
        return true
    }
}
#endif
