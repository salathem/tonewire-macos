// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine

/// What the window shows once everything is set up: what goes out on the left, what comes in on the right.
struct StatusPage: View {
    let model: AppModel

    var body: some View {
        let channels = model.report.setup?.channels ?? 2
        VStack(alignment: .leading, spacing: Look.betweenFields) {
            if let missing = model.report.missingAdapter {
                AdapterLine(model: model, missing: missing, isWide: channels > 8)
            }
            HStack(alignment: .top, spacing: Look.betweenFields) {
                FieldView(model: model, content: model.sending)
                FieldView(model: model, content: model.receiving)
            }
            CueLine(model: model, channels: channels).frame(height: 21).padding(.horizontal, 4)
            HStack(spacing: 6) {
                CueText(model: model)
                Spacer(minLength: 8)
                Button(Words.changeSettings.text) { model.beginChange() }.fixedSize()
            }
            .frame(height: 21).padding(.horizontal, 4)
        }
        .font(.system(size: 12))
        .padding(Look.margin)
        .frame(width: Look.windowWidth(channels))
        .background(Color(Look.window))
        #if DEMO
        .overlay { DetailsInside(model: model) }
        #endif
        .font(.system(size: 12))
    }
}

/// The network adapter is not there, and what to take instead. It never takes another one by itself.
private struct AdapterLine: View {
    @Bindable var model: AppModel
    let missing: MissingAdapter
    let isWide: Bool

    var body: some View {
        Group {
            // With 64 channels there is no room for a second line on a small screen.
            if isWide {
                HStack(spacing: 12) {
                    sentence.lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    choice.frame(width: 320)
                }
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    sentence.fixedSize(horizontal: false, vertical: true)
                    choice
                }
            }
        }
        .padding(.horizontal, Look.fieldMargin).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(Look.field), in: .rect(cornerRadius: Look.fieldCorner))
    }

    private var sentence: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(Look.orange))
                .accessibilityHidden(true)
            Text((missing.others.isEmpty ? Words.adapterGone : .adapterMissing).with(missing.title))
        }
    }

    @ViewBuilder private var choice: some View {
        if !missing.others.isEmpty {
            HStack(spacing: 6) {
                Picker(Words.interface.text, selection: $model.adapterChoice) {
                    if model.adapterChoice == nil {
                        Text(Words.interfaceChoose.text).tag(WiredInterface.ID?.none)
                    }
                    ForEach(missing.others) { one in
                        Text((one.isConnected ? Words.interfaceConnected : .interfaceNotConnected)
                            .with(one.title))
                            .tag(WiredInterface.ID?.some(one.id))
                    }
                }
                .labelsHidden().buttonSizing(.flexible).controlSize(.small)
                .frame(maxWidth: 260)
                Button(Words.adapterTake.text) { model.takeAdapter() }.controlSize(.small).fixedSize()
                    .disabled(model.adapterChoice == nil)
            }
        }
    }
}

/// With what somebody listens to a single channel, and how loud.
private struct CueLine: View {
    @Bindable var model: AppModel
    let channels: Int

    var body: some View {
        HStack(spacing: 8) {
            Text(Words.listenWith.text).foregroundStyle(.quiet).fixedSize()
            Picker(Words.listenWith.text, selection: $model.cueDevice) {
                Text(Words.listenWithNothing.text).tag(String?.none)
                if let gone = model.cueDevice, !model.cueDevices.contains(where: { $0.id == gone }) {
                    Text(Words.listenWithMissing.with(model.cueDeviceName ?? gone)).tag(String?.some(gone))
                }
                ForEach(model.cueDevices) { Text($0.name).tag(String?.some($0.id)) }
            }
            .labelsHidden().buttonSizing(.flexible).controlSize(.small)
            .frame(width: Look.outputsWidth(channels))
            Slider(value: $model.cueVolume, in: CueVolume.range) { Text(Words.volume.text) }
                .labelsHidden().controlSize(.small).frame(width: 80).padding(.leading, 6)
                .help("\(Words.volume.text): \(Int(model.cueVolume.rounded())) dB")
                .disabled(model.cueDevice == nil)
            Spacer(minLength: 0)
        }
        .disabled(!model.hasCue)
    }
}

/// What somebody is listening to. Otherwise, where the clock comes from.
private struct CueText: View {
    let model: AppModel

    var body: some View {
        if let problem = model.cueProblem {
            Text(problem).font(.system(size: 9.5)).foregroundStyle(Color(Look.orange)).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true).help(problem)
        } else if model.cueState == .waiting {
            Text(Words.incomingChecking.text).foregroundStyle(.quiet)
        } else if model.cueState == .playing, let heard = model.heard {
            HStack(spacing: 6) {
                Image(systemName: "headphones")
                Text(AppModel.text(heard))
            }
            .foregroundStyle(Color(Look.blueWords))
        } else {
            ClockLine(line: model.clockLine)
        }
    }
}

/// A text with the name of something in it. If there is not enough room, only the name gets shorter:
/// everything else says what happens with it.
struct NamedText: Equatable {
    /// Stands for the name. A name may be anything, also a word of the text, so nobody searches for it.
    static let place = "\u{FFFC}"

    let before: String
    let name: String
    let after: String

    init(_ name: String, in text: String) {
        guard let place = text.range(of: Self.place) else {
            (before, self.name, after) = (text, "", "")
            return
        }
        (before, self.name, after) = (
            String(text[..<place.lowerBound]), name, String(text[place.upperBound...])
        )
    }

    var text: String { before + name + after }
}

private struct ClockLine: View {
    let line: NamedText

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: line.before).fixedSize()
            if !line.name.isEmpty { Text(verbatim: line.name).truncationMode(.tail) }
            if !line.after.isEmpty { Text(verbatim: line.after).fixedSize() }
        }
        .foregroundStyle(.quiet).lineLimit(1).help(line.text)
        .accessibilityElement(children: .ignore).accessibilityLabel(line.text)
        .accessibilityAddTraits(.isStaticText)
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
                // Whoever gives up does not want what is only half written.
                .onKeyPress(.escape) {
                    text = "\(value)"
                    return .ignored
                }
                .onChange(of: isWriting) { if !$1 { finish() } }
                .onChange(of: text) { if isLive { take() } }
            Text(verbatim: "ms").foregroundStyle(.secondary).accessibilityHidden(true)
            // The usual arrows are only twelve points high each.
            Stepper(title, value: Binding { value } set: { change(to: $0) }, in: range).labelsHidden()
                .controlSize(.large)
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
