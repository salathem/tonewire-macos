// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import SwiftUI

/// The two halves of the window. They are built exactly alike.
enum Side: CaseIterable { case sending, receiving }

/// What the levels show, from 0 to 1 by channel, and who draws them.
///
/// It is not part of what SwiftUI watches, on purpose: the levels move 15 times per second, and SwiftUI would
/// look through the whole window every time. This way only what has really moved is drawn anew.
final class LevelBoard {
    private(set) var levels: [Side: [Double]] = [:]
    private let views = NSHashTable<LevelView>.weakObjects()

    func show(_ new: [Side: [Double]]) {
        levels = new
        for view in views.allObjects { view.show(new[view.side] ?? []) }
    }

    fileprivate func add(_ view: LevelView) {
        views.add(view)
        view.show(levels[view.side] ?? [])
    }
}

/// The levels of one row of channels, from -60 dB to full level.
///
/// Only the empty ones are drawn, and only once. What moves are layers that show more or less of one and the
/// same picture. So nothing has to be painted 15 times per second.
final class LevelView: NSView {
    fileprivate var side = Side.sending
    /// The first one is 0.
    fileprivate var channels = 0..<0 { didSet { if channels != oldValue { rebuild() } } }
    /// Nothing can ever come there.
    fileprivate var pale: Set<Int> = [] { didSet { if pale != oldValue { needsDisplay = true } } }
    private var levels: [Double] = []
    /// Of all channels of this side, as somebody has said it last.
    private var last: [Double] = []
    private var fills: [CALayer] = []

    /// Above -12 dB it is loud, above -3 dB nearly at the limit.
    private static let steps: [(from: Double, color: NSColor)] = [
        (0, Look.green), (0.8, Look.yellow), (0.95, Look.red),
    ]

    /// A full level, one point wide and a hundred high.
    private static let full: CGImage? = {
        let context = CGContext(
            data: nil, width: 1, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        for step in steps {
            context?.setFillColor(step.color.cgColor)
            context?.fill(CGRect(x: 0, y: step.from * 100, width: 1, height: 100 - step.from * 100))
        }
        return context?.makeImage()
    }()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // The headphones below say what every channel is.
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("There is no such file") }

    private func rebuild() {
        fills.forEach { $0.removeFromSuperlayer() }
        fills = channels.map { _ in
            let fill = CALayer()
            (fill.contents, fill.masksToBounds, fill.cornerRadius) = (Self.full, true, Look.levelCorner)
            // No blur between the colors, and nothing glides by itself.
            fill.magnificationFilter = .nearest
            fill.actions = Dictionary(
                uniqueKeysWithValues: ["bounds", "position", "contentsRect", "hidden"].map { ($0, NSNull()) })
            fill.isHidden = true
            layer?.addSublayer(fill)
            return fill
        }
        levels = []
        show(last)
        needsDisplay = true
    }

    fileprivate func show(_ all: [Double]) {
        last = all
        let height = bounds.height
        guard height > 0 else { return }
        if levels.count != fills.count { levels = fills.map { _ in 0 } }
        for (i, channel) in channels.enumerated() {
            let level = channel < all.count && !pale.contains(channel) ? all[channel] : 0
            // Half a point is not worth it, except at the end: then it should be empty.
            guard abs(level - levels[i]) * height >= 0.5 || (level == 0) != (levels[i] == 0) else { continue }
            levels[i] = level
            #if DEMO
            Self.moved += 1
            #endif
            fills[i].isHidden = level == 0
            fills[i].frame = CGRect(
                x: Self.left(i), y: 0, width: Look.levelWidth, height: max(1, height * level))
            fills[i].contentsRect = CGRect(x: 0, y: 0, width: 1, height: max(0.01, level))
        }
    }

    #if DEMO
    /// How often any of them moved.
    static var moved = 0
    #endif

    private static func left(_ i: Int) -> Double {
        Double(i) * Look.place + (Look.place - Look.levelWidth) / 2
    }

    override func draw(_: NSRect) {
        for (i, channel) in channels.enumerated() {
            Look.emptyLevel.withAlphaComponent(pale.contains(channel) ? Look.pale : 1).setFill()
            NSBezierPath(
                roundedRect: NSRect(x: Self.left(i), y: 0, width: Look.levelWidth, height: bounds.height),
                xRadius: Look.levelCorner, yRadius: Look.levelCorner
            ).fill()
        }
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        levels = []
        show(last)
        needsDisplay = true
    }
}

/// The same in SwiftUI.
struct LevelRow: NSViewRepresentable {
    let board: LevelBoard
    let side: Side
    let channels: Range<Int>
    let pale: Set<Int>

    func makeNSView(context _: Context) -> LevelView {
        let view = LevelView()
        update(view)
        return view
    }

    func updateNSView(_ view: LevelView, context _: Context) { update(view) }

    private func update(_ view: LevelView) {
        (view.side, view.channels, view.pale) = (side, channels, pale)
        board.add(view)
    }
}
