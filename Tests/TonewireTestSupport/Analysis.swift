// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin

package func decibels(_ ratio: Double) -> Double { 20 * log10(ratio) }

extension Double {
    /// For what a test prints.
    package func text(_ digits: Int = 1) -> String {
        let factor = pow(10, Double(digits))
        // Without a minus in front of a zero.
        return "\((self * factor).rounded() / factor + 0)"
    }
}

/// How large the step between two samples of a sine may be if it fades out or in within 5 ms.
package func gentleStep(_ hertz: Double, level: Double, rate: Double = 48_000) -> Float {
    Float(level * (2 * sin(.pi * hertz / rate) + 1.5 / (0.005 * rate)) * 1.005)
}

/// What a sound consists of, if it should be a single sine.
package struct SineFit {
    /// How far everything else is below it, in decibels.
    package let distance: Double
    package let level: Double
    package let hertz: Double

    /// Finds the level, the phase, the constant part and the exact frequency close to `hertz`.
    package init(_ sound: some Collection<Float>, near hertz: Double, rate: Double) {
        let values = sound.map(Double.init)
        let middle = Double(values.count) / 2
        var w = 2 * .pi * hertz / rate
        var (a, b, c, rest) = (0.0, 0.0, 0.0, 0.0)
        for round in 0..<5 {
            // The normal equations for a · cos + b · sin + c + dw · (what changes with the frequency).
            var m = [[Double]](repeating: [Double](repeating: 0, count: 5), count: 4)
            for (i, value) in values.enumerated() {
                let t = Double(i) - middle
                let (cosine, sine) = (cos(w * t), sin(w * t))
                let row = [cosine, sine, 1, round == 0 ? 0 : t * (b * cosine - a * sine), value]
                for j in 0..<4 { for k in 0..<5 { m[j][k] += row[j] * row[k] } }
            }
            if round == 0 { m[3][3] = 1 }
            let x = Self.solve(m)
            (a, b, c) = (x[0], x[1], x[2])
            w += x[3]
            rest = 0
            for (i, value) in values.enumerated() {
                let t = Double(i) - middle
                let error = value - (a * cos(w * t) + b * sin(w * t) + c)
                rest += error * error
            }
        }
        level = (a * a + b * b).squareRoot()
        self.hertz = w * rate / (2 * .pi)
        distance = decibels(level / 2.0.squareRoot() / (rest / Double(values.count)).squareRoot())
    }

    private static func solve(_ equations: [[Double]]) -> [Double] {
        var m = equations
        let n = m.count
        for i in 0..<n {
            let p = (i..<n).max { abs(m[$0][i]) < abs(m[$1][i]) }!
            m.swapAt(i, p)
            for j in 0..<n where j != i {
                let factor = m[j][i] / m[i][i]
                for k in i...n { m[j][k] -= factor * m[i][k] }
            }
        }
        return (0..<n).map { m[$0][n] / m[$0][$0] }
    }
}

/// The thread sanitizer makes everything about ten times slower and allocates memory of its own. So whatever counts
/// allocations or measures time means nothing next to it.
package let hasThreadSanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init") != nil
