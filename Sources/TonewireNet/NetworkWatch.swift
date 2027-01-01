// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import TonewireCore

/// Knows in which network this computer is, and lets something out only where somebody has allowed it (SPEC
/// sections 3 and 7).
///
/// **Without it nothing goes out at all.** A `StreamSender` and a `NetworkClockLeader` need its `permit`. In
/// a network that it does not know yet, they stay silent until somebody answers. A program that nobody
/// operates has to give that answer by itself, and should know what it does.
///
/// It also starts and stops the `clock`, so that the ports 319 and 320 are only taken where somebody needs
/// them.
///
/// ```swift
/// let watch = NetworkWatch(interface: "en7", networks: stored, wantsToSend: true)
/// let sender = StreamSender(interface: "en7", permit: watch.permit, clock: watch.clock)
/// watch.start { /* show `watch.status`, and store `watch.networks` */ }
/// // If the status is `.asking`, and somebody has answered:
/// watch.answer(sends: true)
/// ```
public final class NetworkWatch: Sendable {
    public enum Status: Equatable, Sendable {
        /// There is no network: no interface, no cable, or it is Wi-Fi.
        case nowhere(NetworkProblem)
        /// The cable is in, but there is no address yet, or it is not certain where we are. Ask nobody
        /// anything.
        case recognising
        /// Nobody has decided yet whether sound may go out here.
        case asking(KnownNetwork)
        /// Somebody has allowed it here, or in every network (`asksFirst`).
        case allowed(KnownNetwork)
        case refused(KnownNetwork)
    }

    /// Only tests change more than the interface and the domain.
    struct Setup: Sendable {
        var interface: String
        var place: @Sendable (_ interface: String) -> NetworkPlace? = NetworkPlace.now
        var sighting: @Sendable (_ interface: String, _ ours: UInt32?) -> NetworkSighting =
            NetworkSighting.now
        var isWiFi: @Sendable (_ interface: String) -> Bool = SendPlace.isWiFi
        /// How long the computer has slept since it was switched on. The clock we use stands still then.
        var slept: @Sendable () -> Int64 = { HostClock.time(ofTicks: mach_continuous_time()) - HostClock.now }
        var secondsSince1970: @Sendable () -> Int64 = { Int64(time(nil)) }
        /// For the rules. A test can let a minute pass in a moment.
        var now: @Sendable () -> Int64 = { HostClock.now }
        var link: @Sendable (_ interface: String) -> String? = LeftPlace.link
        var boot: @Sendable () -> String? = LeftPlace.boot
    }

    private struct Content {
        var rules: NetworkRules
        /// Why there cannot be any network here.
        var obstacle: NetworkProblem? = .noInterface
        var withoutAddressSince: Int64?
        var clockRuns = false
        var reported: (status: Status, networks: [KnownNetwork])?
        // In the time of the `permit`.
        /// When it last began to look, and has said what it saw. And our own address then.
        var looked: Int64 = .min
        var place: NetworkPlace?
        var beat: Int64 = 0
        /// Only what was seen after that counts: the program was halted until then, or the address is another
        /// one.
        var countsFrom: Int64 = .min
    }

    private final class Run: Sendable {
        let isClosing = Atomic(false)
        let changed: @Sendable () -> Void
        init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
    }

    /// In milliseconds. The `permit` closes by itself after three seconds.
    private static let lookAgainAfter = 250
    private static let askForWiFiAfter = 5 * FrameTime.second
    /// If there was no beat for so long, the program was halted, or the computer was asleep.
    private static let haltedAfter = FrameTime.second

    /// For a `StreamSender`, and for whoever wants to show its status. It is started and stopped here only.
    public let clock: NetworkClock
    public let permit = SendPermit()
    private let setup: Setup
    private let content: Mutex<Content>
    private let run = Mutex<Run?>(nil)
    private let waker = Waker()

    /// - Parameters:
    ///   - interface: The name the system uses, for example `en7`. For another one, make another watch.
    ///   - domain: Of the network clock, 0 to 127.
    ///   - networks: What `networks` was the last time. **If it cannot be read, give an empty list:** then
    ///     nothing is allowed anywhere, and it asks again.
    ///   - wantsToSend: `false`: this computer only listens, and nobody has to be asked.
    ///   - left: Where the program was before it began anew, see `left`.
    public convenience init(
        interface: String, domain: UInt8 = 0, networks: [KnownNetwork], wantsToSend: Bool,
        left: LeftPlace? = nil
    ) {
        self.init(
            Setup(interface: interface), NetworkClock(interface: interface, domain: domain), networks,
            wantsToSend, left: left)
    }

    init(
        _ setup: Setup, _ clock: NetworkClock, _ networks: [KnownNetwork], _ wantsToSend: Bool,
        left: LeftPlace? = nil
    ) {
        (self.setup, self.clock) = (setup, clock)
        var rules = NetworkRules(networks: networks, wantsToSend: wantsToSend)
        if let left, left.interface == setup.interface, left.boot == setup.boot(), left.time <= setup.now(),
            // The clock of the rules stands still while the computer sleeps, and then it may be elsewhere.
            abs(setup.slept() - left.slept) < FrameTime.second / 2
        {
            let isSameCable = left.link != nil && left.link == setup.link(setup.interface)
            rules.resume(left.network, left.address, left: left.time, isSameCable: isSameCable)
        }
        content = Mutex(Content(rules: rules))
    }

    deinit { stop() }

    // MARK: - From any thread

    public var status: Status { content.withLock { Self.status($0) } }

    /// The cable is in, but there has been no address of ours since then, in the time of `HostClock`. `nil`:
    /// there is one, or no cable. With a router it takes about five seconds. If it takes much longer, nobody
    /// gives us one, and somebody should know. Nobody is told when time goes by, so ask again.
    public var withoutAddressSince: Int64? { content.withLock(\.withoutAddressSince) }

    /// Ours, as somebody saw it last. `nil`: there is none.
    public var address: UInt32? { content.withLock { $0.place?.address } }

    /// Where we are now, for the next one if this program is about to end. Whoever begins within a minute after
    /// that, and gives it to a new watch, need not find out anew which network this is. `nil`: it is not
    /// certain, or nobody has decided anything here.
    public var left: LeftPlace? {
        guard let boot = setup.boot() else { return nil }
        let here = content.withLock { content -> (network: KnownNetwork, address: UInt32)? in
            guard content.obstacle == nil, content.rules.isProven, let network = content.rules.here,
                  network.sends != nil, let address = content.place?.address
            else { return nil }
            return (network, address)
        }
        return here.map {
            LeftPlace(
                interface: setup.interface, network: $0.network.id, address: $0.address, time: setup.now(),
                slept: setup.slept(), boot: boot, link: setup.link(setup.interface))
        }
    }

    /// The clock begins anew, if anybody needs it. Whoever follows it goes on at the last speed meanwhile.
    public func reopenClock() { content.withLock { if $0.clockRuns { clock.start() } } }

    /// Store this whenever it has changed, and give it back the next time.
    public var networks: [KnownNetwork] { content.withLock(\.rules.networks) }

    public var wantsToSend: Bool {
        get { content.withLock(\.rules.wantsToSend) }
        set { change { $0.wantsToSend = newValue } }
    }

    /// `false`: sound may go out in every network at once, and nobody is asked, unless somebody has said no
    /// there. Only for a computer that never goes elsewhere, and only if somebody has chosen that.
    public var asksFirst: Bool {
        get { content.withLock(\.rules.asksFirst) }
        set { change { $0.asksFirst = newValue } }
    }

    /// Whether sound may go out in the network where we are now. It stays so until somebody says otherwise.
    /// `false`: there is no network at the moment, so nothing was decided.
    @discardableResult public func answer(sends: Bool) -> Bool { change { $0.answer(sends: sends) } }

    /// Whether this computer may lead the clock of the network where we are now.
    @discardableResult public func giveClock(_ yes: Bool) -> Bool { change { $0.lead(yes) } }

    /// Somebody has edited the list.
    public func replace(_ networks: [KnownNetwork]) { change { $0.replace(networks) } }

    /// Returns at once. Calls `changed` on some thread whenever `status` or `networks` have changed.
    public func start(_ changed: @escaping @Sendable () -> Void) {
        let new = Run(changed)
        run.withLock { run in
            run?.isClosing.store(true, ordering: .relaxed)
            run = new
        }
        waker.wake()
        // If the system has no thread left, nothing is allowed. That is the safe side.
        _ = startThread("Tonewire networks") { [weak self, setup, waker] in
            var eye = Eye(slept: setup.slept())
            while !new.isClosing.load(ordering: .relaxed) {
                guard let self else { return }
                self.look(&eye, new)
                waker.wait(atMost: Self.lookAgainAfter)
            }
        }
        _ = startThread("Tonewire beat", isRealTime: true) { [weak self] in
            while !new.isClosing.load(ordering: .relaxed) {
                guard let self else { return }
                self.beat(new)
                usleep(UInt32(Self.lookAgainAfter * 1000))
            }
        }
    }

    /// Says that everything is as before, also if the system takes long to say anything about the network. So
    /// nobody is silent only because of that. But if the program was halted in the meantime, or if our own
    /// address has changed, it says nothing until somebody has looked again: it may be in another network by
    /// now. The kernel itself knows the address, so asking for it does not take long.
    private func beat(_ run: Run) {
        let place = setup.place(setup.interface)
        content.withLock { content in
            guard !run.isClosing.load(ordering: .relaxed) else { return }
            let now = permit.timeNow
            let wasHalted = content.beat > 0 && now - content.beat >= Self.haltedAfter
            let isElsewhere = content.looked > .min && place != content.place
            if wasHalted || isElsewhere { content.countsFrom = now }
            content.beat = now
            if content.looked > content.countsFrom { permit.renew() }
        }
    }

    /// Nothing may go out any more, and nobody is told.
    public func stop() {
        run.withLock { run in
            run?.isClosing.store(true, ordering: .relaxed)
            run = nil
        }
        waker.wake()
        content.withLock { content in
            permit.close()
            content.withoutAddressSince = nil
            if content.clockRuns { clock.stop() }
            content.clockRuns = false
        }
    }

    // MARK: - Deciding

    @discardableResult private func change<T>(_ change: (inout NetworkRules) -> T) -> T {
        let run = run.withLock(\.self)
        let (result, hasChanged) = content.withLock { content in
            let result = change(&content.rules)
            return (result, run != nil && publish(&content))
        }
        if hasChanged { run?.changed() }
        return result
    }

    /// Everybody else sees what is true now. In this order: whatever must not go out is stopped first.
    private func publish(_ content: inout Content) -> Bool {
        let rules = content.rules
        permit.set(connection: rules.connection, sound: rules.maySend, clock: rules.mayLead)
        if rules.needsClock != content.clockRuns {
            content.clockRuns = rules.needsClock
            if rules.needsClock { clock.start() } else { clock.stop() }
        }
        let (status, networks) = (Self.status(content), rules.networks)
        if let last = content.reported, last.status == status, last.networks == networks { return false }
        content.reported = (status, networks)
        return true
    }

    private static func status(_ content: borrowing Content) -> Status {
        if let obstacle = content.obstacle { return .nowhere(obstacle) }
        guard let here = content.rules.here else { return .recognising }
        return switch here.sends {
        case true?: .allowed(here)
        case false?: .refused(here)
        case nil: content.rules.asksFirst ? .asking(here) : .allowed(here)
        }
    }

    // MARK: - Looking

    /// What only the thread knows.
    private struct Eye {
        var slept: Int64
        var place: NetworkPlace?
        var isWiFi = false
        var askedForWiFi: Int64?
    }

    private func look(_ eye: inout Eye, _ run: Run) {
        let (now, begin) = (HostClock.now, permit.timeNow)
        let slept = setup.slept()
        let hasSlept = slept - eye.slept > FrameTime.second / 2
        let place = setup.place(setup.interface)
        // The same name may stand for another adapter now.
        if place != eye.place || hasSlept { eye.askedForWiFi = nil }
        if place != nil, eye.askedForWiFi.map({ now - $0 >= Self.askForWiFiAfter }) ?? true {
            (eye.isWiFi, eye.askedForWiFi) = (setup.isWiFi(setup.interface), now)
        }
        var sighting = place == nil ? NetworkSighting(isLinked: false, address: nil)
            : setup.sighting(setup.interface, place?.address)
        if eye.isWiFi { sighting.isLinked = false }
        (eye.slept, eye.place) = (slept, place)
        let hasChanged = content.withLock { content in
            // Perhaps somebody has stopped it while it was looking.
            guard !run.isClosing.load(ordering: .relaxed) else { return false }
            // It was halted while it was looking, or the system took very long. What it saw may be old by
            // now.
            guard permit.timeNow - begin < Self.haltedAfter else { return false }
            (content.looked, content.place) = (begin, place)
            content.obstacle = place == nil ? .noInterface : eye.isWiFi ? .wiFi
                : sighting.isLinked ? nil : .noAddress
            content.withoutAddressSince = content.obstacle != nil || place?.address != nil
                ? nil : content.withoutAddressSince ?? now
            if hasSlept {
                content.rules.wokeUp(at: setup.now())
                // What the clock said before that is worth nothing any more.
                if content.clockRuns { (content.clockRuns, _) = (false, clock.stop()) }
            }
            content.rules.look(sighting, at: setup.now(), clock: setup.secondsSince1970())
            return publish(&content)
        }
        if hasChanged { run.changed() }
    }
}
