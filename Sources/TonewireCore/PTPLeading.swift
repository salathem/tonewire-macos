// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

// What a `NetworkClockLeader` has to calculate and to decide. Nothing in here sends anything.

/// Writes the messages of a network clock (PTPv2, IEEE 1588-2008) with two steps: first a `Sync`, and when it
/// is known when that went out, a `Follow_Up` that says so.
public struct PTPWriter: Sendable {
    /// Eight `Sync` per second and one `Announce` every two seconds, as usual for audio. All devices on a
    /// network should expect the same.
    public static let syncInterval = FrameTime.second / 8
    public static let announceInterval = 2 * FrameTime.second
    private static let powers: (sync: Int8, announce: Int8, question: Int8) = (-3, 1, 0)

    /// Of a computer that only leads because nobody else does. Every device that is meant to lead is better
    /// than this. 255 would be even lower, but that is what devices say that must never lead.
    public static func grandmaster(_ identity: UInt64) -> Grandmaster {
        Grandmaster(
            priority1: 254, clockClass: 248, accuracy: 0xFE, variance: 0xFFFF, priority2: 254,
            identity: identity)
    }

    public let domain: UInt8
    public let sender: PTPMessage.Sender

    public init(identity: UInt64, domain: UInt8) {
        sender = PTPMessage.Sender(clock: identity, port: 1)
        self.domain = domain
    }

    /// `time` is only roughly right in here.
    public func sync(_ sequence: UInt16, at time: Int64) -> [UInt8] {
        header(0, 44, sequence, flags: 2, control: 0, Self.powers.sync) + Self.timestamp(time)
    }

    /// `sent`: when the `Sync` with the same number has gone out.
    public func followUp(_ sequence: UInt16, sent: Int64) -> [UInt8] {
        header(8, 44, sequence, control: 2, Self.powers.sync) + Self.timestamp(sent)
    }

    public func announce(_ sequence: UInt16) -> [UInt8] {
        let g = Self.grandmaster(sender.clock)
        let quality = [0, g.priority1, g.clockClass, g.accuracy] + Self.number(g.variance) + [g.priority2]
        // The last byte: the time comes from an oscillator of our own.
        return header(11, 64, sequence, control: 5, Self.powers.announce) + Self.timestamp(0)
            + Self.number(UInt16(bitPattern: g.utcOffset)) + quality + Self.number(g.identity)
            + Self.number(g.stepsRemoved) + [0xA0]
    }

    /// `received`: when the question has come.
    public func answer(to question: Question, received: Int64) -> [UInt8] {
        header(9, 54, question.sequence, correction: question.correction, control: 3, Self.powers.question)
            + Self.timestamp(received) + Self.number(question.sender.clock)
            + Self.number(question.sender.port)
    }

    /// Somebody wants to know how long the way through the network is (`Delay_Req`).
    public struct Question: Equatable, Sendable {
        public let domain: UInt8
        public let sender: PTPMessage.Sender
        public let sequence: UInt16
        /// Goes back unchanged.
        fileprivate let correction: UInt64

        /// `nil`: this is something else, or a broken one.
        public init?(_ raw: UnsafeRawBufferPointer) {
            guard raw.count >= 44, raw[0] & 0x0F == 1, raw[1] & 0x0F == 2 else { return nil }
            func number(_ start: Int, _ count: Int) -> UInt64 {
                (0..<count).reduce(0) { $0 << 8 | UInt64(raw[start + $1]) }
            }
            let length = Int(number(2, 2))
            guard length >= 44, length <= raw.count else { return nil }
            domain = raw[4]
            sender = PTPMessage.Sender(clock: number(20, 8), port: UInt16(number(28, 2)))
            sequence = UInt16(number(30, 2))
            correction = number(8, 8)
        }
    }

    private func header(
        _ kind: UInt8, _ length: UInt16, _ sequence: UInt16, flags: UInt8 = 0, correction: UInt64 = 0,
        control: UInt8, _ power: Int8
    ) -> [UInt8] {
        // The second byte of the flags stays zero: our time counts from any moment, and nobody has checked
        // it.
        var bytes = [kind, 2] + Self.number(length) + [domain, 0, flags, 0]
        bytes += Self.number(correction) + [0, 0, 0, 0]
        bytes += Self.number(sender.clock) + Self.number(sender.port) + Self.number(sequence)
        return bytes + [control, UInt8(bitPattern: power)]
    }

    /// 48 bits for the seconds, 32 for the nanoseconds.
    private static func timestamp(_ time: Int64) -> [UInt8] {
        let time = max(0, time)
        return number(UInt64(time / FrameTime.second)).suffix(6) + number(UInt32(time % FrameTime.second))
    }

    private static func number(_ value: some FixedWidthInteger) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }
}

/// The time that a leader gives. **It never jumps and never runs backwards,** also when somebody sets the
/// clock of the computer, and its speed changes so slowly that everybody who follows it stays with it.
public struct LeaderTime: Sendable {
    /// Per second: 0.2 millionths. From one ordinary clock to another that takes a few minutes.
    private static let speedChange = 0.2e-6
    /// No clock is that wrong. Whoever says so is not believed.
    public static let speedLimit = 500e-6
    /// After that, the numbers of a clock that has stopped may already mean another day.
    private static let continuesFor = 6 * 3600 * FrameTime.second

    private var host: Int64
    private var network: Int64
    /// What does not fit into whole nanoseconds.
    private var rest = 0.0
    /// So much it runs faster than the clock of this computer.
    public private(set) var speed: Double

    /// It begins anywhere. `time`: what it should show at `host`, which is a time on our own clock.
    public init(at host: Int64, showing time: Int64) {
        (self.host, network, speed) = (host, time, 0)
    }

    /// It goes on where another clock has stopped, so that nobody notices a jump.
    ///
    /// - Parameters:
    ///   - clock: the last one that was read.
    ///   - near: what that clock showed at `arrival`, within half a second. The numbers of the frames alone
    ///     begin anew once a day.
    ///
    /// `nil`: that was too long ago, or the two do not belong together.
    public init?(continuing clock: ClockEstimator.Clock, near: Int64, at arrival: Int64, now: Int64) {
        guard abs(now - clock.time) < Self.continuesFor, abs(now - arrival) < Self.continuesFor
        else { return nil }
        let frame = clock.timestamp(at: Double(arrival))
        let (roughly, since) = FrameTime.frame(at: near)
        let off = Int64(Int32(bitPattern: roughly &- frame))
        guard abs(off) <= Int64(FrameTime.rate) / 2 else { return nil }
        // When the frame that both mean began, on both clocks.
        network = near - Int64(since.rounded()) - FrameTime.duration(ofFrames: off)
        host = Int64(clock.time(of: frame).rounded())
        let measured = ClockEstimator.Clock.nominal / clock.frameDuration - 1
        speed = min(max(measured, -Self.speedLimit), Self.speedLimit)
        advance(to: now, aim: speed)
    }

    /// What it shows at this time of our own clock. Only for times close to the last `advance`.
    public func time(at host: Int64) -> Int64 {
        let passed = host - self.host
        return network + passed + Int64((Double(passed) * speed + rest).rounded())
    }

    /// Our own clock has stood still for so long, because the computer has slept. The time of the network has
    /// not.
    public mutating func skip(_ duration: Int64) { network += max(0, duration) }

    /// `aim`: so much faster than our own clock it should run in the end.
    public mutating func advance(to host: Int64, aim: Double) {
        let passed = host - self.host
        guard passed > 0 else { return }
        let more = Double(passed) * speed + rest
        network += passed + Int64(more.rounded())
        rest = more - more.rounded()
        self.host = host
        guard aim.isFinite else { return }
        let change = Self.speedChange * Double(passed) / 1e9
        let limited = min(max(aim, -Self.speedLimit), Self.speedLimit)
        speed += min(max(limited - speed, -change), change)
    }
}

/// Decides whether this computer may be the clock of the network right now. It only gives way: whoever else
/// is there leads, even if they were worse by the rules of IEEE 1588.
///
/// Only two of our own kind compare themselves, because both would give way for ever. They are equally good,
/// so the one with the lower identity stays.
public struct ClockElection: Sendable {
    public enum State: Equatable, Sendable {
        /// Until then nobody else must be heard.
        case listening(until: Int64)
        /// Somebody else leads.
        case following
        /// It says that it is there, but gives no time yet. If two begin at the same moment, one of them
        /// still gives way before anybody follows it.
        case introducing(until: Int64)
        case leading
    }

    /// So many messages of a clock must be missing before it counts as gone.
    private static let missing: Int64 = 3
    /// Also for a clock that does not say how often it announces itself.
    private static let usualPause = PTPWriter.announceInterval

    public let domain: UInt8
    public let ours: PTPMessage.Sender
    private let listenFor, introduceFor: Int64
    public private(set) var state: State
    /// The clock that leads instead of us, if it has said its name.
    public private(set) var other: Grandmaster?
    /// How often it announces itself.
    private var otherPause = ClockElection.usualPause
    /// Then the other one has been gone for long enough.
    private var otherUntil = Int64.min
    /// Whose messages do not matter: they pass on our own time, like a switch that takes part in it, or they
    /// are of our own kind and are just giving way.
    private var harmless: Set<PTPMessage.Sender> = []
    private static let limit = 64

    /// - Parameter listenFor: at least twelve seconds. A little chance in it keeps two from beginning
    ///   together.
    public init(identity: UInt64, domain: UInt8, listenFor: Int64, introduceFor: Int64, now: Int64) {
        ours = PTPMessage.Sender(clock: identity, port: 1)
        self.domain = domain
        self.listenFor = listenFor
        self.introduceFor = introduceFor
        state = .listening(until: now + listenFor)
    }

    /// Everything that comes, also what we have sent ourselves.
    public mutating func hear(_ message: PTPMessage, at now: Int64) {
        guard message.domain == domain, message.sender != ours else { return }
        if case .announce(let grandmaster) = message.content {
            let givesWay = isActive && isOneOfUs(grandmaster) && ours.clock < grandmaster.identity
            guard grandmaster.identity != ours.clock, !givesWay else {
                if harmless.count < Self.limit { harmless.insert(message.sender) }
                return
            }
            harmless.remove(message.sender)
            (other, otherPause) = (grandmaster, message.interval ?? Self.usualPause)
        } else if harmless.contains(message.sender) {
            return
        }
        // Also if it gives the time without saying who it is. In doubt somebody else leads.
        otherUntil = now + max(listenFor, Self.missing * otherPause + otherPause / 2)
        (state, harmless) = (.following, [])
    }

    private var isActive: Bool {
        switch state {
        case .introducing, .leading: true
        case .listening, .following: false
        }
    }

    /// It says exactly the same of itself as we do.
    private func isOneOfUs(_ grandmaster: Grandmaster) -> Bool {
        grandmaster == PTPWriter.grandmaster(grandmaster.identity)
    }

    /// What is true now, if nothing more has come.
    public mutating func look(at now: Int64) {
        switch state {
        case .following where now >= otherUntil:
            // It has already been quiet for as long as we would have to listen.
            (state, other, otherPause) = (.introducing(until: now + introduceFor), nil, Self.usualPause)
        case .listening(let until) where now >= until:
            state = .introducing(until: now + introduceFor)
        case .introducing(let until) where now >= until:
            state = .leading
        default: break
        }
    }

    /// Something about the network has changed, or the computer has slept. Nothing that was heard before
    /// counts.
    public mutating func startOver(at now: Int64) {
        (state, other, otherPause) = (.listening(until: now + listenFor), nil, Self.usualPause)
        (otherUntil, harmless) = (.min, [])
    }
}
