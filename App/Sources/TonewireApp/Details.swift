// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireCore
import TonewireEngine

/// What somebody wants to know more about.
enum Detail: Equatable {
    /// Why this half of the window has its light, and what to do.
    case side(Side)
    /// `at`: the channel where its bar begins. If it goes on in the next row, there are several.
    case stream(FieldContent.Bar.Kind, at: Int)
}

extension EnvironmentValues {
    /// A popover is a window of its own, and macOS moves every window onto the screen. So whoever draws or
    /// clicks without a screen gets the details inside of the window.
    @Entry var detailsPlace = DetailsPlace.popover
}

enum DetailsPlace {
    case popover
    /// In the middle of the window.
    case inside
    /// Not at all. Only the model knows that they are open.
    case nowhere
}

extension View {
    /// Points to this, as long as somebody wants to know more about it. A click elsewhere or the escape key
    /// closes it.
    func detailsPopover(_ model: AppModel, _ detail: Detail) -> some View {
        modifier(DetailsPopover(model: model, detail: detail))
    }
}

private struct DetailsPopover: ViewModifier {
    let model: AppModel
    let detail: Detail
    @Environment(\.detailsPlace) private var place

    func body(content: Content) -> some View {
        content.popover(
            isPresented: Binding { place == .popover && model.details == detail } set: {
                if !$0 { model.dismiss(detail) }
            },
            arrowEdge: .bottom
        ) { DetailsView(model: model, detail: detail) }
    }
}

struct DetailsView: View {
    let model: AppModel
    let detail: Detail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch detail {
            case .side(.sending): SendingReason(model: model)
            case .side(.receiving): ReceivingReason(model: model)
            case .stream(.own(let place), _): OwnDetails(model: model, place: place)
            case .stream(.incoming(let slot), _):
                if let report = model.report.incoming.first(where: { $0.stream.slot == slot }) {
                    IncomingDetails(model: model, report: report)
                }
            case .stream: EmptyView()
            }
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 350)
    }
}

#if DEMO
/// The same without a screen, see `DetailsPlace`.
struct DetailsInside: View {
    let model: AppModel
    @Environment(\.detailsPlace) private var place

    var body: some View {
        if place == .inside, let detail = model.details {
            ZStack {
                Button { model.details = nil } label: { Color.black.opacity(0.18).contentShape(.rect) }
                    .buttonStyle(.plain).focusable(false).accessibilityHidden(true)
                DetailsView(model: model, detail: detail)
                    .background(Color(Look.window), in: .rect(cornerRadius: Look.fieldCorner))
            }
        }
    }
}
#endif

// MARK: - A half of the window

private struct SendingReason: View {
    let model: AppModel

    var body: some View {
        let explanation = Explanation(model.report)
        Text(title(explanation)).font(.system(size: 14, weight: .bold))
        if model.isRefusedHere { Paragraph(Words.refusedText.text) } else if !model.sending.isOff {
            Paragraph(explanation.text)
            if let detail = explanation.detail { Paragraph(detail, isQuiet: true).textSelection(.enabled) }
            if model.report.isCardOutdated, model.report.light != .orange(.cardOutdated) {
                WarningText(text: Words.cardOutdatedText.text)
            }
            if model.report.light.isFine {
                Paragraph(model.activity, isQuiet: true)
                // Nobody can choose a card that is not there.
                if model.report.programs.isEmpty, let name = model.report.cardName {
                    Paragraph(Words.chooseCard.with(name), isQuiet: true)
                }
            }
        }
        if case .asking(let network) = model.report.place, model.sending.question != nil {
            if !network.hasRouter { Paragraph(Words.networkNoRouter.text, isQuiet: true) }
            HStack(spacing: 6) {
                Button(Words.askYes.text) { model.answer(sends: true) }
                Button(Words.askNo.text) { model.answer(sends: false) }
            }
        }
        if model.isRefusedHere { Button(Words.askYes.text) { model.answer(sends: true) } }
        if let help = explanation.help {
            Button(Words.openSystemSettings.text) { model.openSettings(help) }
        }
    }
}

extension SendingReason {
    private func title(_ explanation: Explanation) -> String {
        if model.isRefusedHere { return Words.refusedHere.text }
        return model.sending.isOff ? Words.sendingIsOff.text : explanation.title
    }
}

private struct ReceivingReason: View {
    let model: AppModel

    var body: some View {
        let wrong = model.report.incoming.filter { $0.state.health != .fine }
        Text(Words.delayReceiving.text).font(.system(size: 14, weight: .bold))
        if model.hasLostIncoming { WarningText(text: Words.incomingLost.text) } else if
            model.report.incoming.isEmpty
        {
            Paragraph(Words.incomingNone.text)
        } else if wrong.isEmpty { Paragraph(Words.greenListeningText.text) }
        ScrollView {
            VStack(spacing: 2) {
                ForEach(wrong) { one in
                    Button { model.click(.incoming(one.stream.slot)) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: one.state.health.symbol).foregroundStyle(one.state.health.color)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(one.stream.name).fontWeight(.semibold)
                                Text(Explanation.sentence(one, model.report.setup) ?? "")
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .wideTarget()
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxHeight: 150).fixedSize(horizontal: false, vertical: true)
        if !model.report.incoming.isEmpty, model.report.programs.isEmpty, let name = model.report.cardName {
            Paragraph(Words.chooseCardAsInput.with(name), isQuiet: true)
        }
    }
}

// MARK: - A stream

private struct OwnDetails: View {
    let model: AppModel
    let place: Int

    var body: some View {
        if let setup = model.report.setup, place < setup.streamCount {
            Head(
                name: setup.streamName(place), address: AppModel.address(setup.groups[place], setup.port),
                state: Explanation(model.report).title)
            VStack(spacing: 2) {
                Line(title: Words.delay.text) {
                    MillisecondField(
                        title: Words.delay.text, range: SoundDelay.sending,
                        value: Binding { setup.sendDelay } set: { model.change(sendDelay: $0) })
                }
                Line(title: Words.measured.text, value: AppModel.withUnit(model.report.outgoingDelay))
                Line(title: Words.stalledTitle.text, value: AppModel.count(model.report.gaps?.stalls))
                if let gaps = model.report.gaps, gaps.stalls > 0 {
                    Line(title: Words.longestStall.text, value: AppModel.withUnit(gaps.longestStall))
                }
                Line(title: Words.leftOutTitle.text, value: AppModel.count(model.report.gaps?.leftOut))
                Line(title: Words.refusedPackets.text, value: AppModel.count(model.report.gaps?.refused))
            }
            let descriptions = model.report.descriptions
            let one = place < descriptions.count ? descriptions[place] : nil
            HStack {
                Button(model.copied != nil ? Words.copied.text : Words.copyDescription.text) {
                    if let one { model.copy(one) }
                }
                .disabled(one == nil)
                Spacer(minLength: 6)
                Button(Words.turnSendingOff.text) { model.turnSendingOff() }
            }
        }
    }
}

private struct IncomingDetails: View {
    let model: AppModel
    let report: IncomingReport

    var body: some View {
        let stream = report.stream
        Head(
            name: stream.name,
            address: AppModel.address(stream.group, stream.port) + " · " + AppModel.inputs(stream.inputs),
            state: Explanation.sentence(report, model.report.setup) ?? Words.incomingPlays.text)
        VStack(spacing: 2) {
            Line(title: Words.delay.text) {
                if stream.delay != nil {
                    Button(Words.delayLikeAll.text) { model.change(delay: nil, of: stream) }.controlSize(
                        .small)
                }
                MillisecondField(
                    title: Words.delayOf.with(stream.name), range: SoundDelay.receiving,
                    value: Binding {
                        stream.delay ?? model.report.setup?.receiveDelay ?? SoundDelay.usual
                    } set: { model.change(delay: $0, of: stream) })
            }
            Line(title: Words.measured.text, value: AppModel.withUnit(report.delay))
            Line(title: Words.leastReserve.text, value: AppModel.withUnit(report.leastReserve))
            Line(title: Words.tooLateTitle.text, value: "\(report.late)")
            Line(title: Words.lostTitle.text, value: "\(report.lost)")
        }
        Button(Words.removeButton.text) { model.askToRemove(report) }
            .accessibilityLabel(Words.removeStream.with(stream.name))
    }
}

// MARK: - Parts

private struct Head: View {
    let name, address, state: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.system(size: 14, weight: .bold)).lineLimit(2)
            Text(address).foregroundStyle(.quiet).textSelection(.enabled)
            Paragraph(state)
        }
    }
}

private struct Paragraph: View {
    let text: String
    let isQuiet: Bool

    init(_ text: String, isQuiet: Bool = false) { (self.text, self.isQuiet) = (text, isQuiet) }

    var body: some View {
        Text(text).foregroundStyle(isQuiet ? Color(Look.quiet) : .primary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct Line<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.quiet)
            Spacer(minLength: 8)
            content
        }
        .frame(minHeight: 17)
    }
}

extension Line where Content == Text {
    init(title: String, value: String) {
        self.init(title: title) { Text(verbatim: value).monospacedDigit() }
    }
}
