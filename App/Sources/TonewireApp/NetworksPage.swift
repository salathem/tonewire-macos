// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore

/// Every network in which this computer has been, and whether sound may go out there.
struct NetworksPage: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text(Words.networksTitle.text).font(.title2.bold())
                HintText(text: Words.networksHelp.text)
            }
            AtMost(height: 420) {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach($model.networkDrafts) { draft in
                            if draft.wrappedValue.id != model.networkDrafts.first?.id { Divider() }
                            NetworkRow(draft: draft)
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8))
            HStack {
                Spacer()
                Button(Words.cancel.text) { model.cancelNetworks() }.keyboardShortcut(.cancelAction)
                Button(Words.done.text) { model.finishNetworks() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Look.margin)
    }
}

private struct NetworkRow: View {
    @Binding var draft: NetworkDraft

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(range).fontWeight(.medium).monospacedDigit()
                    if draft.isHere {
                        Text(Words.networkNow.text).font(.caption.weight(.semibold))
                            .foregroundStyle(Color(Look.blueWords))
                    }
                }
                Text(remarks).font(.caption).foregroundStyle(.secondary)
            }
            .opacity(draft.choice == .forgotten ? 0.4 : 1)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Picker(range, selection: $draft.choice) {
                if draft.network.sends == nil {
                    Text(Words.networkUnanswered.text).tag(NetworkDraft.Choice.unanswered)
                }
                Text(Words.networkSends.text).tag(NetworkDraft.Choice.sends)
                Text(Words.networkSilent.text).tag(NetworkDraft.Choice.silent)
                Text(Words.networkForget.text).tag(NetworkDraft.Choice.forgotten)
            }
            .labelsHidden().fixedSize()
        }
        // The same above and below, no matter how many lines there are.
        .padding(.vertical, 8)
    }

    private var network: KnownNetwork { draft.network }

    /// Version 0.3.0 has not stored it.
    private var range: String { network.range.isEmpty ? Words.networkUnknown.text : network.range }

    private var remarks: String {
        let router = network.hasRouter ? Words.networkRouter : .networkRouterMissing
        let date = Date(timeIntervalSince1970: Double(network.lastSeen))
        let seen = draft.isHere ? nil
            : network.lastSeen > 0
                ? Words.networkSeen.with(date.formatted(date: .numeric, time: .omitted))
                : Words.networkUnseen.text
        return [router.text, seen, network.givesClock ? Words.networkGetsClock.text : nil]
            .compactMap(\.self).joined(separator: " · ")
    }
}

/// As high as what is in it, but never higher than that. Whatever is in it has to scroll then.
struct AtMost: Layout {
    let height: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ())
    {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
