// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import SwiftUI

/// All sizes and colors of the window. They are the same in the program for Windows, see `brand/window` in
/// the project "tonewire". Change them there first.
enum Look {
    // MARK: A channel
    /// From one channel to the next.
    static let place = 21.0
    static let levelWidth = 9.0
    static let levelCorner = 2.5
    static let gap = 3.0
    static let headphones = CGSize(width: 18, height: 17)
    static let headphonesCorner = 4.0
    static let pale = 0.35

    /// Up to eight channels there is one row, otherwise rows of sixteen.
    static func places(_ channels: Int) -> Int { channels > 8 ? 16 : 8 }
    static func levelHeight(_ channels: Int) -> Double { channels > 8 ? 42 : 56 }

    // MARK: A stream
    static let barHeight = 18.0
    static let barCorner = 5.0
    static func barWidth(_ channels: Int) -> Double { Double(channels) * place - 3 }

    // MARK: The window
    static let margin = 16.0
    static let fieldMargin = 12.0
    static let fieldCorner = 10.0
    static let betweenFields = 12.0
    /// Light and title, and two lines of numbers. Always as high, so that nothing below ever moves.
    static let headHeight = 49.0
    static let titleHeight = 17.0
    static let numberHeight = 11.0
    /// Two buttons in place of the second line. They reach a little into the space below it.
    static let answerTop = 36.0
    static let answerHeight = 17.0
    /// The visible part of the smallest screen that a Mac with this system usually has, without the menu
    /// bar, the Dock and the title of the window.
    static let highestPage = 660.0
    /// The settings and the other pages are as wide as the window with eight channels.
    static let pageWidth = windowWidth(8)
    static func outputsWidth(_ channels: Int) -> Double { channels > 8 ? 192 : 119 }

    static func fieldWidth(_ channels: Int) -> Double { Double(places(channels)) * place + 2 * fieldMargin }
    static func windowWidth(_ channels: Int) -> Double {
        2 * fieldWidth(channels) + betweenFields + 2 * margin
    }

    // MARK: Colors
    static let window = color(light: 0xFFFFFF, dark: 0x1F1F1F)
    static let field = color(light: 0xF8F8F8, dark: 0x292929)
    static let emptyLevel = color(light: 0xE8E8E8, dark: 0x383838)
    static let button = color(light: 0xEDEDED, dark: 0x3D3D3D)
    static let quiet = color(light: 0x737373, dark: 0x9E9E9E)
    static let green = color(0x40BF61)
    static let yellow = color(0xFFCC33)
    static let red = color(0xF24D40)
    static let orange = color(0xF58F1F)
    static let blue = color(0x0A73F2)
    /// For words and dashed bars. Darker ones could not be read in the dark.
    static let blueWords = color(light: 0x0A73F2, dark: 0x4A9BFF)

    private static func color(_ number: Int) -> NSColor { color(light: number, dark: number) }

    private static func color(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let number = isDark ? dark : light
            func part(_ shift: Int) -> Double { Double(number >> shift & 0xFF) / 255 }
            return NSColor(srgbRed: part(16), green: part(8), blue: part(0), alpha: 1)
        }
    }
}

extension ShapeStyle where Self == Color {
    static var quiet: Color { Color(nsColor: Look.quiet) }
}

extension Color {
    init(_ look: NSColor) { self.init(nsColor: look) }
}
