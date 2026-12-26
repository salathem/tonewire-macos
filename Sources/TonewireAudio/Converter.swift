// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

/// Calculates the sound at any place between two frames. With a ratio that need not be a round number it makes
/// up for two things at once: different rates, and clocks that do not run at the same speed.
///
/// A sinc filter with a Kaiser window. It needs `half` frames ahead of the place, and that is all the delay it
/// causes: 0.33 ms at 48 kHz.
struct Converter: ~Copyable, @unchecked Sendable {
    /// As long as the rate does not go down.
    static let shortestHalf = 16
    private static let steps = 256
    /// Mirror images end up about 90 dB lower.
    private static let beta = 9.0

    /// How many frames it needs on each side of a place.
    let half: Int
    /// For every step between two frames one weight per frame, always eight together. One step more than there
    /// are, to blend into. After `init` nobody changes them.
    private let weights: UnsafeMutablePointer<SIMD8<Float>>
    /// So many times eight weights belong to one step.
    private let groups: Int

    init(from rate: Double, to newRate: Double) {
        // If the rate goes down, the filter must be longer by the same factor. Otherwise it would already muffle
        // what people can still hear.
        half = Self.shortestHalf * Int(max(1, rate / newRate).rounded(.up))
        let width = 2 * half
        groups = width / 8
        weights = .allocate(capacity: (Self.steps + 1) * groups)
        weights.initialize(repeating: .zero, count: (Self.steps + 1) * groups)
        // And what the lower rate cannot hold must go.
        let limit = min(1, newRate / rate)
        var row = [Double](repeating: 0, count: width)
        for step in 0...Self.steps {
            let fraction = Double(step) / Double(Self.steps)
            for i in 0..<width {
                let x = Double(i - half + 1) - fraction
                let place = x / Double(half)
                let sinc = x == 0 ? 1 : sin(.pi * limit * x) / (.pi * limit * x)
                row[i] = abs(place) < 1 ? sinc * Self.bessel(Self.beta * (1 - place * place).squareRoot()) : 0
            }
            let sum = row.reduce(0, +)
            for i in 0..<width { weights[step * groups + i / 8][i % 8] = Float(row[i] / sum) }
        }
    }

    deinit { weights.deallocate() }

    private static func bessel(_ x: Double) -> Double {
        var (sum, term) = (1.0, 1.0)
        for k in 1..<50 {
            term *= (x / 2 / Double(k)) * (x / 2 / Double(k))
            sum += term
        }
        return sum
    }

    /// `count` samples, each at the place `places[i]` plus `fractions[i]` (from 0 to 1). `ring` starts again after
    /// `mask` + 1 frames, and behind its end the first 2 · `half` frames stand once more.
    func convert(
        _ ring: UnsafePointer<Float>, mask: Int, at places: UnsafePointer<Int>, _ fractions: UnsafePointer<Double>,
        count: Int, into target: UnsafeMutablePointer<Float>, stride: Int
    ) {
        for i in 0..<count {
            let place = Float(fractions[i]) * Float(Self.steps)
            let step = min(Int(place), Self.steps - 1)
            let share = place - Float(step)
            let row = weights + step * groups
            let sound = UnsafeRawPointer(ring + ((places[i] - half + 1) & mask))
            var sum = SIMD8<Float>.zero
            for group in 0..<groups {
                let weight = row[group] + (row[group + groups] - row[group]) * share
                sum += sound.loadUnaligned(fromByteOffset: group * 32, as: SIMD8<Float>.self) * weight
            }
            target[i * stride] = sum.sum()
        }
    }
}
