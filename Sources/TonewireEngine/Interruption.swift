// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What the engine has to begin anew for another setup. The `Worker` goes by it, and so does everybody who
/// wants to know before how long the sound will pause. So the two never say different things.
struct Restart: OptionSet {
    let rawValue: Int
    /// Our own streams end. Before others begin, somebody has to listen whether their addresses are free.
    static let sending = Restart(rawValue: 1)
    /// The streams from the network have to be fetched again.
    static let receiving = Restart(rawValue: 2)
    /// The card is opened again, with other channels or with blocks of another length.
    static let card = Restart(rawValue: 4)
    static let sendDelay = Restart(rawValue: 8)
    static let receiveDelay = Restart(rawValue: 16)

    init(rawValue: Int) { self.rawValue = rawValue }

    /// `nil`: nothing was set up, or nothing will be.
    init(from old: Setup?, to new: Setup?, _ incoming: Incoming) {
        guard let old, let new else {
            self = old == new ? [] : [.sending, .receiving, .card]
            return
        }
        self = []
        if !old.isSameWork(as: new) { insert(.sending) }
        if old.channels != new.channels { formUnion([.receiving, .card]) }
        if old.interface != new.interface { insert(.receiving) }
        if old.cardFrames(incoming) != new.cardFrames(incoming) { insert(.card) }
        if old.sendDelay != new.sendDelay { insert(.sendDelay) }
        if old.receiveDelay != new.receiveDelay { insert(.receiveDelay) }
    }
}

/// How long the sound pauses because somebody changes the setup.
public enum Interruption: Equatable, Sendable {
    /// So short that nobody would count.
    case moment
    /// About so long, in steps of five.
    case seconds(Int)

    /// To listen whether an address is free, and then to begin.
    static let sending = Interruption.seconds(15)
    /// To fetch the streams from the network and to look at their packets. We have measured 1.3 seconds.
    static let receiving = Interruption.moment

    /// `nil`: nobody would notice anything, because it changes nothing about the sound, or because nobody
    /// plays or records anything right now.
    init?(_ restart: Restart, from old: Setup, to new: Setup, _ report: Report) {
        let isUsed = !report.programs.isEmpty || report.isSounding
        // Whoever only wants to listen from now on has chosen that it ends.
        let goesOut = report.isSending && isUsed && old.sends && new.sends
        let comesIn = report.incoming.contains(where: \.state.isPlaying) && !report.programs.isEmpty
        // Another name of the card makes all programs lose it for a moment.
        let losesCard = !restart.isDisjoint(with: .card) || report.cardName != new.name
        if goesOut, restart.contains(.sending) { self = Self.sending } else if
            comesIn, restart.contains(.receiving)
        {
            self = Self.receiving
        } else if goesOut && (losesCard || restart.contains(.sendDelay))
            || comesIn && (losesCard || restart.contains(.receiveDelay) && report.hasUsualDelay)
        {
            self = .moment
        } else { return nil }
    }
}

extension Report {
    /// At least one stream that plays has no delay of its own.
    fileprivate var hasUsualDelay: Bool { incoming.contains { $0.state.isPlaying && $0.stream.delay == nil } }
}

extension Setup {
    /// So many frames the card gives and takes at once with it.
    func cardFrames(_ incoming: Incoming) -> Int {
        SoundDelay.cardFrames(
            sending: sendDelay, receiving: [receiveDelay] + incoming.streams.compactMap(\.delay))
    }
}
