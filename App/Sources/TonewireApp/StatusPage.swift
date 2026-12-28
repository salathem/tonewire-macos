// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine

/// What the window shows once everything is set up. Nothing on it can disturb the sound.
struct StatusPage: View {
    let model: AppModel

    var body: some View {
        let explanation = Explanation(model.report)
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                Image(systemName: model.report.light.symbol)
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(.black.opacity(0.75))
                    .frame(width: 96, height: 96)
                    .background(model.report.light.color.gradient, in: .circle)
                    .accessibilityHidden(true)
                Text(explanation.title).font(.title2.bold())
                Text(explanation.text).foregroundStyle(.secondary)
                if let detail = explanation.detail {
                    Text(detail).font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                }
                if let help = explanation.help {
                    Button(Words.openSystemSettings.text) { model.openSettings(help) }
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(model.activity).font(.headline).fixedSize(horizontal: false, vertical: true)
                // Nobody can choose a card that is not there.
                if model.report.programs.isEmpty, model.report.light.isFine, let setup = model.report.setup {
                    Text(Words.chooseCard.with(model.report.cardName ?? setup.name)).font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LevelBars(bars: model.bars)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if let setup = model.report.setup {
                    Text(Self.address(setup)).textSelection(.enabled)
                }
                HStack {
                    Button(model.hasCopied ? Words.copied.text : Words.copyDescription.text) {
                        model.copyDescription()
                    }
                    .disabled(model.report.descriptions.isEmpty)
                    Spacer()
                    Button(Words.changeSettings.text) { model.askToChange() }
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .padding(24)
    }

    private static func address(_ setup: Setup) -> String {
        let all = setup.groups.map(IPv4.text)
        // As a text, because nobody writes a port with a separator.
        let port = "\(setup.port)"
        guard let first = all.first, let last = all.last, first != last else {
            return Words.addressIs.with(all.first ?? "", port)
        }
        return Words.addressesAre.with(first, last, port)
    }
}

/// One bar for every channel, from -60 dB to full level.
struct LevelBars: View {
    let bars: [Double]

    var body: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 14), count: bars.count > 8 ? 4 : 1)
        LazyVGrid(columns: columns, spacing: 5) {
            ForEach(bars.indices, id: \.self) { channel in
                HStack(spacing: 8) {
                    Text(verbatim: "\(channel + 1)").font(.caption.monospacedDigit()).foregroundStyle(
                        .secondary
                    )
                    .frame(width: 18, alignment: .trailing)
                    Bar(value: bars[channel])
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Words.level.text)
        .accessibilityValue(Text((bars.max() ?? 0).formatted(.percent.precision(.fractionLength(0)))))
    }

    private struct Bar: View {
        let value: Double

        var body: some View {
            GeometryReader { place in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    // Above -12 dB it is loud, above -3 dB nearly at the limit.
                    LinearGradient(
                        stops: [
                            .init(color: .green, location: 0), .init(color: .green, location: 0.78),
                            .init(color: .yellow, location: 0.82), .init(color: .yellow, location: 0.93),
                            .init(color: .red, location: 0.96),
                        ], startPoint: .leading, endPoint: .trailing)
                        .mask(alignment: .leading) { Capsule().frame(width: place.size.width * value) }
                }
            }
            .frame(height: 8)
        }
    }
}
