// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireEngine

/// One half of the window: light and title, two lines of numbers, the channels. Sending and receiving are the
/// same view.
struct FieldView: View {
    let model: AppModel
    let content: FieldContent

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // All of it can be clicked, and says the whole sentence then.
            Button { model.open(.side(content.side)) } label: { head }
                .buttonStyle(.plain)
                .detailsPopover(model, .side(content.side))
                .accessibilityLabel(content.title)
                .accessibilityValue(
                    content.question ?? ([content.delay] + second).joined(separator: ", "))
                .accessibilityHint(Words.detailsHint.text)
                .overlay(alignment: .topLeading) {
                    if content.question != nil { AnswerButtons(model: model).offset(y: Look.answerTop) }
                }
            ForEach(content.rows, id: \.lowerBound) {
                ChannelRow(model: model, content: content, channels: $0)
            }
        }
        .padding(Look.fieldMargin)
        .frame(width: Look.fieldWidth(content.channels), alignment: .leading)
        .background(Color(Look.field), in: .rect(cornerRadius: Look.fieldCorner))
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle().fill(content.lamp.color).frame(width: 9, height: 9)
                Text(content.title).font(.system(size: 14, weight: .bold))
            }
            .frame(height: Look.titleHeight)
            VStack(alignment: .leading, spacing: 2) {
                Text(content.question ?? content.delay)
                    .foregroundStyle(content.question == nil ? .quiet : .primary)
                // Both buttons lie there, above all of this.
                if content.question != nil { Text(verbatim: " ") } else if let reason = content.reason {
                    Text(reason).foregroundStyle(content.lamp == .orange ? Color(Look.orange) : .quiet)
                } else { counts }
            }
            .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.quiet).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: Look.headHeight, alignment: .topLeading)
        .opacity(content.isOff ? 0.6 : 1)
        .contentShape(.rect)
    }

    private var second: [String] { content.reason.map { [$0] } ?? content.counts.map(\.text) }

    private var counts: some View {
        HStack(spacing: 0) {
            ForEach(Array(content.counts.enumerated()), id: \.offset) { i, count in
                Text(verbatim: i > 0 ? " · " : "")
                Text(count.text).foregroundStyle(count.isNew ? Color(Look.orange) : .quiet)
            }
        }
    }
}

/// Whether sound may go out in this network.
struct AnswerButtons: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 5) {
            ForEach([true, false], id: \.self) { sends in
                Button { model.answer(sends: sends) } label: {
                    Text((sends ? Words.askYes : .askNo).text)
                        .font(.system(size: 10.5, weight: .medium)).lineLimit(1)
                        .foregroundStyle(sends ? .white : .primary)
                        .padding(.horizontal, 8).frame(height: Look.answerHeight)
                        .background(Color(sends ? Look.blue : Look.button), in: .rect(cornerRadius: 5))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Up to 16 channels next to each other, with their streams above them.
private struct ChannelRow: View {
    let model: AppModel
    let content: FieldContent
    let channels: ClosedRange<Int>

    var body: some View {
        let width = Double(channels.count) * Look.place
        VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                Color.clear.frame(width: width, height: Look.barHeight)
                ForEach(content.bars.filter { $0.channels.overlaps(channels) }) { bar in
                    let part = bar.channels.clamped(to: channels)
                    BarView(model: model, bar: bar, first: part.lowerBound, channels: part.count)
                        .offset(x: Double(part.lowerBound - channels.lowerBound) * Look.place + 1.5)
                }
            }
            VStack(spacing: Look.gap) {
                LevelRow(
                    board: model.board, side: content.side,
                    channels: channels.lowerBound - 1..<channels.upperBound,
                    pale: Set(channels.filter { content.bar(on: $0) == nil }.map { $0 - 1 })
                )
                .frame(width: width, height: Look.levelHeight(content.channels))
                HStack(spacing: 0) {
                    ForEach(channels, id: \.self) { channel in
                        let bar = content.bar(on: channel)
                        VStack(spacing: Look.gap) {
                            Text(verbatim: "\(channel)").font(.system(size: 9).monospacedDigit())
                                .foregroundStyle(.quiet).frame(height: Look.numberHeight)
                                .accessibilityHidden(true)
                            Headphones(model: model, side: content.side, channel: channel, name: bar?.name)
                        }
                        .frame(width: Look.place).opacity(bar == nil ? Look.pale : 1)
                    }
                }
            }
        }
    }
}

/// A stream, or the place for the next one.
private struct BarView: View {
    let model: AppModel
    let bar: FieldContent.Bar
    /// If it goes on in the next row, there is one of these in every row.
    let first: Int
    /// So many of them are in this row.
    let channels: Int

    var body: some View {
        Button { model.click(bar.kind, at: first) } label: {
            Group { if bar.kind.isOffer { offer } else { stream } }
                .frame(width: Look.barWidth(channels), height: Look.barHeight)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .detailsPopover(model, .stream(bar.kind, at: first))
        .help(offerText ?? bar.name)
        .accessibilityLabel(offerText ?? Words.detailsOf.with(bar.name))
    }

    private var offerText: String? {
        switch bar.kind {
        case .add: Words.addStream.text
        case .turnOn: Words.turnSendingOn.text
        case .allowHere: Words.sendHere.text
        default: nil
        }
    }

    private var offer: some View {
        HStack(spacing: 4) {
            Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
            if channels > 6 { Text(offerText ?? "") } else if channels > 2, bar.kind == .add {
                Text(Words.addStreamShort.text)
            }
        }
        .font(.system(size: 11)).foregroundStyle(Color(Look.blueWords)).lineLimit(1)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RoundedRectangle(cornerRadius: Look.barCorner)
                .strokeBorder(
                    Color(Look.blueWords).opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
    }

    private var stream: some View {
        HStack(spacing: 3) {
            sign
            if channels > 1 {
                Text(bar.name).font(.system(size: channels < 4 ? 9.5 : 10.5, weight: .medium)).lineLimit(1)
            }
            if channels > 3 { Spacer(minLength: 0) }
            if channels > 5 {
                Image(systemName: "ellipsis").font(.system(size: 10, weight: .bold)).foregroundStyle(.quiet)
            }
        }
        .padding(.horizontal, channels < 4 ? 3 : 5)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            bar.health == .problem ? Color(Look.orange).opacity(0.18) : Color(Look.button),
            in: .rect(cornerRadius: Look.barCorner))
        .opacity(bar.health == .off ? Look.pale : 1)
    }

    @ViewBuilder private var sign: some View {
        if bar.health == .off {
            Circle().fill(.quiet).frame(width: 6, height: 6)
        } else if bar.health == .problem || channels > 3 {
            Image(systemName: bar.health.symbol).font(.system(size: 10)).foregroundStyle(bar.health.color)
        } else { Circle().fill(bar.health.color).frame(width: 6, height: 6) }
    }
}

/// Below a channel: it is heard as long as somebody presses.
private struct Headphones: View {
    let model: AppModel
    let side: Side
    let channel: Int
    /// Of the stream. `nil`: there is none.
    let name: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        let isHeard = model.heard == Heard(side: side, channel: channel)
        Button {} label: {
            Image(systemName: "headphones").font(.system(size: 9, weight: .medium))
                .foregroundStyle(isHeard ? .white : Color(Look.quiet).opacity(model.canHear ? 1 : 0.5))
                .frame(width: Look.headphones.width, height: Look.headphones.height)
                .background(
                    Color(isHeard ? Look.blue : Look.button), in: .rect(cornerRadius: Look.headphonesCorner))
                .contentShape(.rect)
        }
        .buttonStyle(HoldStyle(press: press))
        .focusable(name != nil).focused($isFocused)
        .onKeyPress(.space, phases: [.down, .up]) { key in
            press(key.phase == .down)
            return .handled
        }
        .onChange(of: isFocused) { if !$1 { press(false) } }
        .allowsHitTesting(name != nil)
        .accessibilityLabel(label)
        .accessibilityHint(Words.listenHint.text)
        .accessibilityAction { model.listenBriefly(side, channel) }
        .accessibilityHidden(name == nil)
    }

    private var label: String {
        let number = (side == .sending ? Words.channelOne : .inputOne).with(channel)
        return [number, name].compactMap(\.self).joined(separator: ", ")
    }

    private func press(_ isOn: Bool) {
        guard name != nil else { return }
        if isOn { model.press(side, channel) } else { model.letGo(side, channel) }
    }
}

/// Says when somebody presses, and when he lets go or goes elsewhere with the mouse.
private struct HoldStyle: ButtonStyle {
    let press: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onChange(of: configuration.isPressed) { press($1) }
    }
}

extension FieldContent.Lamp {
    var color: Color {
        switch self {
        case .green: Color(Look.green)
        case .yellow: Color(Look.yellow)
        case .orange: Color(Look.orange)
        case .off: Color(Look.quiet).opacity(0.5)
        }
    }
}

extension FieldContent.Bar.Health {
    var color: Color {
        switch self {
        case .fine: Color(Look.green)
        case .waiting, .off: .quiet
        case .problem: Color(Look.orange)
        }
    }

    var symbol: String {
        switch self {
        case .fine: "checkmark.circle.fill"
        case .waiting: "hourglass"
        case .off: "circle.dashed"
        case .problem: "exclamationmark.triangle.fill"
        }
    }
}
