// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine

/// What the window shows once everything is set up. Whatever goes out cannot be disturbed here.
struct StatusPage: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            LightView(model: model)
            Divider()
            if let setup = model.report.setup, setup.sends {
                SendingView(model: model, setup: setup)
                Divider()
            }
            IncomingView(model: model)
            Divider()
            HStack(alignment: .center) {
                if model.showsDelay {
                    Text(Words.delayRemark.text).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(Words.changeSettings.text) { model.askToChange() }.font(.callout)
            }
        }
        .padding(20)
    }
}

private struct LightView: View {
    let model: AppModel

    var body: some View {
        let explanation = Explanation(model.report)
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: model.report.light.symbol)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.black.opacity(0.75))
                .frame(width: 66, height: 66)
                .background(model.report.light.color.gradient, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(explanation.title).font(.title2.bold())
                Text(explanation.text).foregroundStyle(.secondary)
                if let detail = explanation.detail {
                    Text(detail).font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                }
                if let help = explanation.help {
                    Button(Words.openSystemSettings.text) { model.openSettings(help) }.controlSize(.small)
                }
                if model.report.isCardOutdated, model.report.light != .orange(.cardOutdated) {
                    WarningText(text: Words.cardOutdatedText.text)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What programs play into the card, and where it goes.
private struct SendingView: View {
    let model: AppModel
    let setup: Setup

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.activity).font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let delay = model.report.outgoingDelay {
                    Text(Words.delayIs.with(AppModel.milliseconds(delay))).font(.callout)
                        .foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
            // Nobody can choose a card that is not there.
            if model.report.programs.isEmpty, model.report.light.isFine {
                HintText(text: Words.chooseCard.with(model.report.cardName ?? setup.name))
            }
            LevelBars(board: model.board, channels: setup.channels)
            HStack {
                Text(Self.address(setup)).textSelection(.enabled).foregroundStyle(.secondary)
                Spacer()
                copyButton
            }
            .font(.callout)
        }
    }

    /// A device takes the description of one stream at a time. So with several of them, somebody chooses one.
    @ViewBuilder private var copyButton: some View {
        let descriptions = model.report.descriptions
        if descriptions.count > 1 {
            Menu(model.copied == nil ? Words.copyDescription.text : Words.copied.text) {
                ForEach(descriptions, id: \.name) { one in Button(one.name) { model.copy(one) } }
            }
            .fixedSize()
        } else {
            Button(model.copied == nil ? Words.copyDescription.text : Words.copied.text) {
                if let one = descriptions.first { model.copy(one) }
            }
            .disabled(descriptions.isEmpty)
        }
    }

    private static func address(_ setup: Setup) -> String {
        // All of them only differ in the last number, see `Setup.problem`.
        let last = setup.streamCount > 1 ? "–\(setup.groups[setup.streamCount - 1] & 0xFF)" : ""
        // As a text, because nobody writes a port with a separator.
        return Words.addressIs.with(IPv4.text(setup.firstGroup) + last, "\(setup.port)")
    }
}

/// What comes from the network, and on which inputs of the card it lies.
private struct IncomingView: View {
    let model: AppModel
    /// More of them scroll, so that the window always fits on a small screen.
    private static let limit = 3

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Words.incomingHeadline.text).font(.headline)
            let all = model.report.incoming
            if all.isEmpty {
                if model.hasLostIncoming { WarningText(text: Words.incomingLost.text) } else {
                    HintText(text: Words.incomingNone.text)
                }
            } else if all.count > Self.limit {
                ScrollView { rows(all).padding(.trailing, 2) }.frame(height: 172)
            } else { rows(all) }
            // Nobody hears anything until a program takes it from there.
            if !all.isEmpty, model.report.programs.isEmpty, let name = model.report.cardName {
                HintText(text: Words.chooseCardAsInput.with(name))
            }
            Button(Words.addStream.text) { model.beginChoice() }.font(.callout)
        }
    }

    private func rows(_ all: [IncomingReport]) -> some View {
        VStack(spacing: 9) { ForEach(all) { IncomingRow(model: model, report: $0) } }
    }
}

private struct IncomingRow: View {
    let model: AppModel
    let report: IncomingReport

    var body: some View {
        let stream = report.stream
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: report.state.symbol).foregroundStyle(report.state.color)
                    .frame(width: 16).accessibilityHidden(true)
                Text(stream.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text(AppModel.inputs(stream.inputs)).font(.callout).foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
                LevelStrip(board: model.board, place: .incoming(stream.slot), channels: 0..<stream.channels)
                    .frame(width: 56, height: 18)
                Button { model.askToRemove(report) } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help(Words.removeStream.with(stream.name))
                    .accessibilityLabel(Words.removeStream.with(stream.name))
            }
            VStack(alignment: .leading, spacing: 3) {
                if let sentence = Explanation.sentence(report, model.report.setup) {
                    Text(sentence).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // Only numbers. Whoever wants another delay clicks on them.
                Button { model.editDelay(of: stream.slot) } label: {
                    HStack(spacing: 3) {
                        Text(AppModel.numbers(report)).monospacedDigit()
                        Image(systemName: isEdited ? "chevron.down" : "chevron.right").imageScale(.small)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(Words.numbersHelp.text)
                .accessibilityLabel(Words.delayChange.with(stream.name))
                .accessibilityValue(AppModel.numbers(report))
                if isEdited { editor }
            }
            .padding(.leading, 24)
        }
    }

    private var isEdited: Bool { model.editedSlot == report.stream.slot }

    private var editor: some View {
        HStack(spacing: 8) {
            MillisecondField(
                title: Words.delayOf.with(report.stream.name), range: SoundDelay.receiving,
                value: Binding {
                    report.stream.delay ?? model.report.setup?.receiveDelay ?? SoundDelay.usual
                } set: { model.change(delay: $0, of: report.stream) })
            Spacer()
            Button(Words.delayLikeAll.text) { model.change(delay: nil, of: report.stream) }
                .disabled(report.stream.delay == nil).controlSize(.small)
        }
    }
}

/// A whole number, to type in or with the two arrows.
struct MillisecondField: View {
    let title: String
    let range: ClosedRange<Int>
    /// It counts with every key. Otherwise only when somebody is done: with the return key, or by going
    /// elsewhere.
    var isLive = false
    @Binding var value: Int
    @State private var text = ""
    @FocusState private var isWriting: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField(title, text: $text)
                .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(width: 48).accessibilityLabel(title)
                .focused($isWriting)
                .onSubmit(finish)
                .onChange(of: isWriting) { if !$1 { finish() } }
                .onChange(of: text) { if isLive { take() } }
            Text(verbatim: "ms").foregroundStyle(.secondary).accessibilityHidden(true)
            Stepper(title, value: Binding { value } set: { change(to: $0) }, in: range).labelsHidden()
        }
        .fixedSize()
        .onAppear { text = "\(value)" }
        .onDisappear(perform: finish)
        // Somebody else has changed it. What is just being written stays: a 1 may become a 15.
        .onChange(of: value) { if written != $1 { text = "\($1)" } }
    }

    /// A little too much is as much as possible. `nil`: that is no number, and changes nothing.
    private var written: Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).map {
            min(max($0, range.lowerBound), range.upperBound)
        }
    }

    private func take() { if let written, written != value { value = written } }

    private func finish() {
        take()
        text = "\(value)"
    }

    private func change(to new: Int) {
        value = new
        text = "\(new)"
    }
}

/// Small and gray: nice to know.
struct HintText: View {
    let text: String

    var body: some View {
        Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// Something that somebody should look at.
struct WarningText: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout)
            .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
    }
}
