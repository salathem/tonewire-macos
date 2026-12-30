// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireCore

/// Keeps one side of the card open, for ever.
struct CardLine {
    /// The card must bring a block at least that often.
    static let blockPatience = 2 * FrameTime.second
    /// So many attempts may fail before somebody is told.
    static let harmlessFailures = 4

    let side: CardSide
    private(set) var isOpen = false
    private var opening = Retry()
    private var failure = CardFailure()
    private var blocks = 0
    private var lastBlock: Int64 = 0

    init(_ side: CardSide) { self.side = side }

    /// Something has changed at the card.
    mutating func hurry() { opening.hurry() }

    /// Usually it goes on by itself after a pause. If not, the usual patience is enough.
    mutating func wakeUp(at now: Int64) {
        lastBlock = now
        opening.hurry()
    }

    mutating func startOver() { opening = Retry() }

    /// It is open, but gives or takes nothing.
    var isFailing: Bool { isOpen && opening.failures > 0 }

    func opensNow(at now: Int64) -> Bool { !isOpen && opening.isDue(at: now) }

    mutating func close(_ card: any SoundCard) {
        if isOpen { card.close(side) }
        isOpen = false
    }

    /// `nil`: it is open, and blocks come. `isIntact`: what the audio system says about it.
    mutating func keepOpen(
        _ card: any SoundCard, isIntact: Bool, at now: Int64, _ open: () throws(CardFailure) -> Void
    ) -> Reason? {
        if isOpen {
            let new = card.blocks(side)
            if new != blocks {
                // Whatever anybody says about the card: it works.
                (blocks, lastBlock) = (new, now)
                opening.startOver()
            } else if !isIntact {
                close(card)
                opening.hurry()
            } else if now - lastBlock >= Self.blockPatience {
                close(card)
                failure = CardFailure()
                opening.failed(at: now)
            }
        }
        if !isOpen, opening.isDue(at: now) {
            do throws(CardFailure) {
                blocks = card.blocks(side)
                try open()
                (isOpen, lastBlock) = (true, now)
            } catch {
                failure = error
                opening.failed(at: now)
            }
        }
        if isOpen, opening.failures == 0 { return nil }
        return opening.failures > Self.harmlessFailures ? .cardFails(failure.number) : .preparing
    }
}
