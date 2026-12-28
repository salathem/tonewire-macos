// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI

/// More to see, if somebody wants to. The whole line can be clicked, not only its small arrow.
struct WideDisclosure<Content: View>: View {
    let title: String
    @Binding var isExpanded: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { isExpanded.toggle() } label: {
                HStack(spacing: 5) {
                    Text(title)
                    Arrow(isDown: isExpanded).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .wideTarget()
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isExpanded ? [.isSelected] : [])
            if isExpanded { content }
        }
    }
}

struct Arrow: View {
    let isDown: Bool

    var body: some View {
        Image(systemName: isDown ? "chevron.down" : "chevron.right").imageScale(.small).accessibilityHidden(
            true)
    }
}

extension View {
    /// A finger's breadth high and as wide as the page: nobody has to aim.
    func wideTarget() -> some View {
        frame(maxWidth: .infinity, minHeight: Target.least, alignment: .leading).contentShape(.rect)
    }

    /// For a small symbol: it can be clicked in a larger square, but takes no more room than before.
    func roomyTarget() -> some View {
        frame(width: Target.least, height: Target.least).contentShape(.rect)
            .padding(-(Target.least - Target.symbol) / 2)
    }
}

enum Target {
    /// Nothing that can be clicked is lower than that, in points.
    static let least = 28.0
    static let symbol = 18.0
}
