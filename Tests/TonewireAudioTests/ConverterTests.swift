// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireAudio

/// The filter alone, with a fixed ratio.
@Suite struct ConverterTests {
    static let cardRates = [44_100.0, 48_000, 88_200, 96_000, 176_400, 192_000]
    /// Every way it is used: from the network to a card, and back.
    static let ways = cardRates.map { (48_000.0, $0) } + cardRates.filter { $0 != 48_000 }.map { ($0, 48_000.0) }

    /// 20 000 frames of a sound through the filter. The clocks differ by 100 millionths on top, so that every step
    /// between two frames is needed.
    private func convert(_ rate: Double, _ newRate: Double, _ sound: (Double) -> Double) -> [Float] {
        let converter = Converter(from: rate, to: newRate)
        let size = 1 << 15
        let ring = (0..<size + 2 * converter.half).map { Float(sound(Double($0) / rate)) }
        var (places, fractions): ([Int], [Double]) = ([], [])
        var place = 200.3
        while place < 20_200 {
            places.append(Int(place))
            fractions.append(place - place.rounded(.down))
            place += rate / newRate * 1.0001
        }
        // Every second sample belongs to somebody else.
        var result = [Float](repeating: 9, count: 2 * places.count)
        converter.convert(ring, mask: size - 1, at: places, fractions, count: places.count, into: &result, stride: 2)
        #expect(stride(from: 1, to: result.count, by: 2).allSatisfy { result[$0] == 9 })
        return stride(from: 0, to: result.count, by: 2).map { result[$0] }
    }

    /// On the way up, everything else also means the mirror images above what the lower rate had.
    @Test("A sine stays a sine at every rate", arguments: ways, [100.0, 1000, 10_000, 16_000])
    func quality(_ way: (Double, Double), hertz: Double) {
        let sound = convert(way.0, way.1) { 0.501 * sin(2 * .pi * hertz * $0) }
        let fit = SineFit(sound, near: hertz * 1.0001, rate: way.1)
        let change = decibels(fit.level / 0.501)
        print("""
            Converter \(Int(way.0)) to \(Int(way.1)) Hz, \(Int(hertz)) Hz: everything else is \(fit.distance.text()) \
            dB below it, level \(change.text(3)) dB
            """)
        #expect(fit.distance > 80 && abs(change) < 0.1)
    }

    /// What is above the lower rate would come back as a wrong tone.
    @Test("No mirror images on the way down", arguments: [
        (96_000.0, 29_000.0), (96_000, 40_000), (96_000, 47_000), (88_200, 30_000), (176_400, 30_000),
        (192_000, 29_000), (192_000, 50_000), (192_000, 70_000), (192_000, 95_000),
    ])
    func noMirrorImages(rate: Double, hertz: Double) {
        let rest = convert(rate, 48_000) { 0.5 * sin(2 * .pi * hertz * $0) }.map { abs($0) }.max()!
        let level = decibels(Double(max(rest, 1e-9)) / 0.5)
        print("Mirror image of \(Int(hertz)) Hz from \(Int(rate)) Hz: \(level.text()) dB")
        #expect(level < -80)
    }

    @Test("It needs less than one millisecond ahead") func ownDelay() {
        for (rate, newRate) in Self.ways {
            let half = Converter(from: rate, to: newRate).half
            #expect(Double(half + 1) / rate < (newRate < rate ? 0.75e-3 : 0.5e-3) && half % 4 == 0)
        }
    }
}
