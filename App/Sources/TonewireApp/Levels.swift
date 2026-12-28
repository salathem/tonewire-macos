// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import SwiftUI

/// What the bars show, from 0 to 1, and who draws them.
///
/// It is not part of what SwiftUI watches, on purpose: the bars move 15 times per second, and SwiftUI would
/// look through the whole window every time. This way only what has really moved is drawn anew.
final class LevelBoard {
    enum Place: Hashable {
        /// What programs play.
        case outgoing
        /// The stream in this slot.
        case incoming(Int)
    }

    private(set) var bars: [Place: [Double]] = [:]
    private let views = NSHashTable<LevelView>.weakObjects()

    func show(_ new: [Place: [Double]]) {
        bars = new
        for view in views.allObjects { view.show(new[view.place] ?? []) }
    }

    fileprivate func add(_ view: LevelView) {
        views.add(view)
        view.show(bars[view.place] ?? [])
    }
}

/// Bars from -60 dB to full level. They only need the time to draw a few rectangles.
final class LevelView: NSView {
    fileprivate var place = LevelBoard.Place.outgoing
    /// Which of the bars it shows, and whether it is a single one that grows to the right.
    fileprivate var channels = 0..<0
    fileprivate var isLying = false
    private var bars: [Double] = []

    /// Above -12 dB it is loud, above -3 dB nearly at the limit.
    private static let steps: [(from: Double, color: NSColor)] = [
        (0, .systemGreen), (0.8, .systemYellow), (0.95, .systemRed),
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        setAccessibilityElement(true)
        setAccessibilityRole(.levelIndicator)
        setAccessibilityLabel(Words.level.text)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("There is no such file") }

    fileprivate func show(_ all: [Double]) {
        let new = channels.map { $0 < all.count ? all[$0] : 0 }
        // Half a point is not worth it, except at the end: then it should be empty.
        let length = isLying ? bounds.width : bounds.height
        let hasMoved = new.count != bars.count || zip(new, bars).contains { new, old in
            abs(new - old) * length >= 0.5 || (new == 0) != (old == 0)
        }
        guard hasMoved else { return }
        bars = new
        needsDisplay = true
    }

    override func accessibilityValue() -> Any? { "\(Int(((bars.max() ?? 0) * 100).rounded())) %" }

    #if DEMO
    /// How often any of them was drawn.
    static var drawn = 0
    #endif

    override func draw(_: NSRect) {
        #if DEMO
        Self.drawn += 1
        #endif
        guard let context = NSGraphicsContext.current?.cgContext, !bars.isEmpty else { return }
        let rooms = Self.rooms(bars.count, in: bounds.size)
        context.setFillColor(NSColor.quaternaryLabelColor.cgColor)
        context.fill(rooms)
        for (i, step) in Self.steps.enumerated() {
            let end = i + 1 < Self.steps.count ? Self.steps[i + 1].from : 1
            let parts = zip(rooms, bars).compactMap { room, value -> CGRect? in
                let (from, to) = (step.from, min(value, end))
                guard to > from else { return nil }
                return isLying
                    ? CGRect(x: room.width * from, y: 0, width: room.width * (to - from), height: room.height)
                    : CGRect(
                        x: room.minX, y: room.height * from, width: room.width,
                        height: room.height * (to - from))
            }
            context.setFillColor(step.color.cgColor)
            context.fill(parts)
        }
    }

    /// Side by side. Eight of them always stand together, like in a stream.
    private static func rooms(_ count: Int, in size: CGSize) -> [CGRect] {
        let gaps = CGFloat((count - 1) / 8) * 4 + CGFloat(count - 1) * 1.5
        let width = (size.width - gaps) / CGFloat(count)
        return (0..<count).map { i in
            CGRect(
                x: CGFloat(i) * (width + 1.5) + CGFloat(i / 8) * 4, y: 0, width: width, height: size.height)
        }
    }
}

/// The same in SwiftUI.
struct LevelStrip: NSViewRepresentable {
    let board: LevelBoard
    let place: LevelBoard.Place
    let channels: Range<Int>
    var isLying = false

    func makeNSView(context _: Context) -> LevelView {
        let view = LevelView()
        update(view)
        return view
    }

    func updateNSView(_ view: LevelView, context _: Context) { update(view) }

    private func update(_ view: LevelView) {
        (view.place, view.channels, view.isLying) = (place, channels, isLying)
        board.add(view)
    }
}

/// The levels of what programs play. Up to eight channels have a line each. More of them stand side by side,
/// so that the window stays small.
struct LevelBars: View {
    let board: LevelBoard
    let channels: Int

    var body: some View {
        VStack(spacing: 4) {
            if channels > 8 {
                // Two rows of 32 are easier to read than one of 64.
                ForEach(Array(stride(from: 0, to: channels, by: 32)), id: \.self) { first in
                    let last = min(channels, first + 32)
                    HStack(spacing: 8) {
                        number("\(first + 1)–\(last)", width: 40)
                        LevelStrip(board: board, place: .outgoing, channels: first..<last).frame(height: 30)
                    }
                }
            } else {
                ForEach(0..<channels, id: \.self) { channel in
                    HStack(spacing: 8) {
                        number("\(channel + 1)", width: 14)
                        LevelStrip(
                            board: board, place: .outgoing, channels: channel..<channel + 1, isLying: true
                        ).frame(height: 6)
                    }
                }
            }
        }
    }

    private func number(_ text: String, width: Double) -> some View {
        Text(verbatim: text).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .frame(width: width, alignment: .trailing).accessibilityHidden(true)
    }
}
