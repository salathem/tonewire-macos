// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Finds the clock that a network follows (PTPv2, SPEC section 7), and reads it. It only listens and
/// calculates.
///
/// Several clocks may announce themselves. Then the one counts that every device in the network must choose,
/// not the loudest or the last one. All of them are read at the same time, so another one can take over at
/// once.
public struct PTPListener: Sendable {
    /// The clock that counts at the moment.
    public struct Followed: Equatable, Sendable {
        public var name: PTPClock
        public var clock: ClockEstimator.Clock
        /// If nothing more comes until then, it has stopped.
        public var isValidUntil: Int64
    }

    /// Half of what a two-step clock says. The other half comes separately, and perhaps even before this one.
    private struct Half {
        var sequence: UInt16
        var arrival: Int64
        var correction: Int64
        /// `nil`: this is the `Sync`.
        var sent: Int64?
    }

    private struct Master {
        let sender: PTPMessage.Sender
        /// `nil`: it has not announced itself yet.
        var grandmaster: Grandmaster?
        /// How many there were, without a long gap.
        var announcements = 0
        /// Then three in a row are missing.
        var isThereUntil = Int64.min
        /// Then its last good `Sync` is too old.
        var isValidUntil = Int64.min
        var heard: Int64
        var halves: [Half] = []
        var estimator = SyncEstimator()

        func isUsable(at now: Int64) -> Bool {
            grandmaster != nil && now <= min(isThereUntil, isValidUntil)
        }

        func isBetter(than other: Master) -> Bool {
            guard let ours = grandmaster, let theirs = other.grandmaster else { return grandmaster != nil }
            if ours.isBetter(than: theirs) { return true }
            // Two ports pass on the same clock. Any rule will do, as long as it always says the same.
            return !theirs.isBetter(than: ours)
                && (sender.clock, sender.port) < (other.sender.clock, other.sender.port)
        }

        mutating func take(_ sent: Int64, _ correction: Int64, _ arrival: Int64, _ interval: Int64?) {
            guard estimator.take(sent + correction, arrival: arrival) else { return }
            isValidUntil = arrival + max(PTPListener.validFor, 3 * (interval ?? 0))
        }

        /// Puts the halves together, whichever comes first.
        mutating func take(_ new: Half, _ interval: Int64?) {
            halves.removeAll { new.arrival - $0.arrival > PTPListener.halvesWait }
            guard let i = halves.firstIndex(where: {
                $0.sequence == new.sequence && ($0.sent == nil) != (new.sent == nil)
            }) else {
                halves.append(new)
                if halves.count > PTPListener.halvesLimit { halves.removeFirst() }
                return
            }
            let other = halves.remove(at: i)
            guard let sent = new.sent ?? other.sent else { return }
            // Only the arrival of the `Sync` counts.
            let arrival = new.sent == nil ? new.arrival : other.arrival
            take(sent, new.correction + other.correction, arrival, interval)
        }
    }

    /// A clock is given up after this time without any `Sync`, or after three of them if they come less
    /// often.
    private static let validFor = 2 * FrameTime.second
    private static let halvesWait = 2 * FrameTime.second
    private static let halvesLimit = 8
    /// Usual for audio, if an `Announce` does not say it.
    private static let usualPause = 2 * FrameTime.second
    /// It remembers no more than this, even if somebody floods the network with names.
    private static let limit = 16
    private static let forgetAfter = 60 * FrameTime.second

    public let domain: UInt8
    private var masters: [Master] = []
    private var chosen: PTPMessage.Sender?
    /// When any clock in this domain last said something, whether it can be followed or not.
    public private(set) var lastHeard: Int64?

    /// 0 to 127. In all others it finds nothing.
    public init(domain: UInt8 = 0) { self.domain = domain }

    /// Any packet that came to the ports of a network clock. `arrival`: when it came, on our own clock.
    public mutating func take(_ packet: UnsafeRawBufferPointer, arrival: Int64) {
        guard let message = PTPMessage(packet), message.domain == domain else { return }
        lastHeard = arrival
        let i = place(of: message.sender, at: arrival)
        masters[i].heard = max(masters[i].heard, arrival)
        switch message.content {
        case .announce(let grandmaster):
            if arrival > masters[i].isThereUntil {
                masters[i].announcements = 0
                // It was gone, and may come back with another time. Only its next `Sync` can tell.
                if masters[i].grandmaster != nil { masters[i].isValidUntil = .min }
            }
            masters[i].announcements += 1
            masters[i].grandmaster = grandmaster
            // The third one that is missing may still be a little late.
            masters[i].isThereUntil = arrival + (message.interval ?? Self.usualPause) * 7 / 2
        case .sync(let sent?):
            masters[i].take(sent, message.correction, arrival, message.interval)
        case .sync(nil):
            let half = Half(sequence: message.sequence, arrival: arrival, correction: message.correction)
            masters[i].take(half, message.interval)
        case .followUp(let sent):
            let half = Half(
                sequence: message.sequence, arrival: arrival, correction: message.correction, sent: sent)
            masters[i].take(half, message.interval)
        }
    }

    private mutating func place(of sender: PTPMessage.Sender, at now: Int64) -> Int {
        if let known = masters.firstIndex(where: { $0.sender == sender }) { return known }
        masters.removeAll { now - $0.heard > Self.forgetAfter }
        if masters.count >= Self.limit {
            let others = masters.indices.filter { masters[$0].sender != chosen }
            masters.remove(at: others.min { masters[$0].heard < masters[$1].heard }!)
        }
        masters.append(Master(sender: sender, heard: now))
        return masters.count - 1
    }

    /// `nil`: there is no clock at the moment, or it has just jumped and nobody knows yet where to.
    public mutating func followed(at now: Int64) -> Followed? {
        let usable = masters.filter { $0.isUsable(at: now) }
        let current = usable.first { $0.sender == chosen }
        // Whoever wants to replace one that works must have announced itself twice. One single stray message
        // must not move the whole network.
        let best = usable.filter { current == nil || $0.sender == chosen || $0.announcements > 1 }
            .reduce(nil as Master?) { best, one in best.map { one.isBetter(than: $0) ? one : $0 } ?? one }
        guard let best, let grandmaster = best.grandmaster else { return nil }
        chosen = best.sender
        guard best.estimator.isCurrent, let clock = best.estimator.clock,
              let name = PTPClock(identity: grandmaster.identity, domain: domain)
        else { return nil }
        return Followed(name: name, clock: clock, isValidUntil: min(best.isValidUntil, best.isThereUntil))
    }
}
