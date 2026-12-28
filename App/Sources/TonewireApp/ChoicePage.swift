// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine

/// Everything that is being announced in the network. One click, and a stream lies on the next free inputs.
struct ChoicePage: View {
    @Bindable var model: AppModel
    @State private var showsByHand: Bool

    init(model: AppModel, showsByHand: Bool = false) {
        self.model = model
        _showsByHand = State(initialValue: showsByHand)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(Words.choiceTitle.text).font(.title2.bold())
            ScrollView {
                VStack(spacing: 2) {
                    if model.choices.isEmpty { empty.padding(10) }
                    ForEach(model.choices) { ChoiceRow(found: $0) { model.choose($0) } }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }
            .frame(height: showsByHand ? 190 : 280)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8))

            WideDisclosure(title: Words.byHand.text, isExpanded: $showsByHand) { byHand }
            if let refusal = model.refusal { WarningText(text: Explanation.reason(refusal)) }
            HStack {
                Spacer()
                Button(Words.done.text) { model.endChoice() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Look.margin)
    }

    @ViewBuilder private var empty: some View {
        if model.report.lacksAddress { WarningText(text: Words.noAddressText.text) } else if
            let problem = model.searchProblem
        {
            let interface = model.report.setup?.interfaceTitle ?? ""
            WarningText(text: Explanation.explain(problem, interface).text)
        } else { HintText(text: Words.choiceNone.text) }
    }

    private var byHand: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField(
                    Words.address.text, text: $model.streamDraft.address, prompt: Text(verbatim: "239.69.1.2")
                )
                .accessibilityLabel(Words.address.text)
                Text(Words.port.text).foregroundStyle(.secondary)
                TextField(Words.port.text, text: $model.streamDraft.port).frame(width: 64)
                    .accessibilityLabel(Words.port.text)
            }
            .textFieldStyle(.roundedBorder).labelsHidden().monospacedDigit()
            HStack {
                Picker(Words.channels.text, selection: $model.streamDraft.channels) {
                    ForEach(1...Incoming.channelLimit, id: \.self) { Text(Words.channelCount($0)).tag($0) }
                }
                .labelsHidden().fixedSize()
                Picker(Words.sampleFormat.text, selection: $model.streamDraft.isL16) {
                    Text(verbatim: "L24").tag(false)
                    Text(verbatim: "L16").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button(Words.takeStream.text) { model.chooseByHand() }
                    .disabled(model.streamDraft.cleanAddress.isEmpty)
            }
            HintText(text: Words.byHandHelp.text)
        }
    }
}

private struct ChoiceRow: View {
    let found: FoundStream
    let choose: (FoundStream) -> Void

    var body: some View {
        let label = [found.entry.stream.name, details, remark].filter { !$0.isEmpty }.joined(separator: ", ")
        if isTaken {
            // Nothing more can be done with it here, but it is not pale either.
            row.accessibilityElement(children: .ignore).accessibilityLabel(label)
        } else {
            Button { choose(found) } label: { row }.buttonStyle(.borderless).disabled(isRefused)
                .accessibilityLabel(label)
        }
    }

    private var row: some View {
        HStack(spacing: 8) {
            Image(systemName: isTaken ? "checkmark.circle.fill" : "plus.circle")
                .foregroundStyle(isTaken ? AnyShapeStyle(.green) : AnyShapeStyle(.tint))
                .opacity(isRefused ? 0 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(found.entry.stream.name).foregroundStyle(isRefused ? .secondary : .primary)
                    .lineLimit(1).truncationMode(.middle)
                Text(details).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(remark).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .contentShape(.rect)
    }

    private var isTaken: Bool { if case .taken = found.state { true } else { false } }
    private var isRefused: Bool { if case .refused = found.state { true } else { false } }

    private var details: String {
        let stream = found.entry.stream
        let all = [Words.channelCount(stream.channels), stream.group]
        let remark = found.entry.seenRecently ? [] : [Words.notSeenRecently.text]
        return (all + remark).joined(separator: " · ")
    }

    private var remark: String {
        switch found.state {
        case .free: ""
        case .taken(let inputs): AppModel.inputs(inputs)
        case .refused(let refusal): Explanation.reason(.refused(refusal))
        }
    }
}
