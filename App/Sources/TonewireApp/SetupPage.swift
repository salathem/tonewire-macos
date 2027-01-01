// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireEngine

/// Everything that can be set, on one page. The first time, and when somebody wants to change it.
struct SetupPage: View {
    @Bindable var model: AppModel
    let isFirst: Bool
    /// Only one of them at a time, so that the page never gets too high for a small screen.
    private enum Part { case more, clock }
    @State private var part: Part?

    init(model: AppModel, isFirst: Bool, showsMore: Bool = false) {
        (self.model, self.isFirst) = (model, isFirst)
        _part = State(initialValue: showsMore || model.comesFromMore ? .more : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            // Usually all of it fits. With everything open it would be too high for a small screen.
            AtMost(height: Look.highestPage - 2 * Look.margin - 40) {
                ScrollView { form }.scrollBounceBehavior(.basedOnSize)
            }
            HStack {
                Spacer()
                if !isFirst {
                    Button(Words.cancel.text) { model.cancelChange() }.keyboardShortcut(.cancelAction)
                }
                Button(Words.done.text) { model.finish() }.keyboardShortcut(.defaultAction)
                    .disabled(model.draft.setup == nil)
            }
        }
        .padding(Look.margin)
        .task {
            // Somebody may plug in the cable only now.
            while !Task.isCancelled {
                await model.searchInterfaces()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // A wrong address must not hide.
        .onChange(of: model.draft.hasWrongAddress) { if $1 { part = .more } }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 13) {
            VStack(alignment: .leading, spacing: 5) {
                Text(isFirst ? Words.setupTitle.text : Words.setupChangeTitle.text).font(.title2.bold())
                if isFirst { HintText(text: Words.setupIntro.text) }
                if isFirst, model.hasLostSetup { WarningText(text: Words.setupLost.text) }
                if !model.facts.hasCard { WarningText(text: Words.setupCardMissing.text) }
            }

            line(.name) {
                TextField(Words.name.text, text: $model.draft.name)
                    .textFieldStyle(.roundedBorder).labelsHidden().accessibilityLabel(Words.name.text)
                if let warning = model.nameWarning { WarningText(text: warning) } else {
                    HintText(text: Words.nameHelp.text)
                }
            }
            line(.channels) {
                Picker(Words.channels.text, selection: $model.draft.channels) {
                    ForEach(Setup.sizes, id: \.self) { size in
                        Text(verbatim: "\(size)").tag(size).accessibilityLabel(Words.channelCount(size))
                    }
                }
                .pickerStyle(.segmented).labelsHidden()
                if let warning = model.channelWarning { WarningText(text: warning) }
                if model.draft.needsFastNetwork { HintText(text: Words.channelsNeedFastNetwork.text) }
            }
            line(.interface) {
                if model.draft.interfaces.isEmpty { WarningText(text: Words.interfaceNone.text) } else {
                    Picker(Words.interface.text, selection: $model.draft.interface) {
                        if model.draft.interface == nil {
                            Text(Words.interfaceChoose.text).tag(WiredInterface.ID?.none)
                        }
                        ForEach(model.draft.interfaces) { one in
                            Text(
                                (one.isConnected ? Words.interfaceConnected : .interfaceNotConnected)
                                    .with(one.title)
                            )
                            .tag(WiredInterface.ID?.some(one.id))
                        }
                    }
                    .labelsHidden()
                }
                HintText(text: Words.interfaceHelp.text)
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle(Words.onlyListens.text, isOn: $model.draft.onlyListens)
                if model.draft.onlyListens {
                    HintText(text: (model.isOnlySilentHere ? Words.onlyListensHere : .onlyListensHelp).text)
                }
                if !isFirst { Toggle(Words.startsAtLogin.text, isOn: $model.startsAtLogin) }
            }

            WideDisclosure(title: Words.more.text, isExpanded: shows(.more)) {
                VStack(alignment: .leading, spacing: 13) {
                    if !model.draft.onlyListens { address }
                    line(.delay) {
                        if !model.draft.onlyListens {
                            delay(.delaySending, SoundDelay.sending, $model.draft.sendDelay)
                        }
                        delay(.delayReceiving, SoundDelay.receiving, $model.draft.receiveDelay)
                        HintText(text: Words.delayHelp.text)
                    }
                    if !isFirst, model.hasNetworks {
                        Button { model.beginNetworks() } label: {
                            HStack(spacing: 5) {
                                Text(Words.networksTitle.text)
                                Arrow(isDown: false).foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                            }
                            .wideTarget()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Nobody needs it to begin with.
            if !isFirst, model.hasClockDesk {
                WideDisclosure(title: Words.clock.text, isExpanded: shows(.clock)) { clock }
                    .padding(.top, -13)
            }

            if isFirst {
                let asksForBoth = model.facts.needsMicrophone && !model.draft.onlyListens
                HintText(text: (asksForBoth ? Words.setupMicrophone : .setupNetwork).text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func shows(_ one: Part) -> Binding<Bool> {
        Binding { part == one } set: { part = $0 ? one : nil }
    }

    private var clock: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(Words.clockTakenFrom.text).fixedSize()
                Picker(Words.clockTakenFrom.text, selection: $model.clockDevice) {
                    Text(Words.clockFromNobody.text).tag(String?.none)
                    if let gone = model.missingClockDevice {
                        Text(Words.listenWithMissing.with(gone)).tag(model.clockDevice)
                    }
                    ForEach(model.clockDevices) { Text($0.name).tag(String?.some($0.id)) }
                }
                .labelsHidden().buttonSizing(.flexible)
            }
            VStack(alignment: .leading, spacing: 4) {
                Toggle(Words.clockGive.text, isOn: $model.givesClock)
                // Whoever takes the computer elsewhere should know that it is off there.
                HintText(text: (model.hasNoRouter ? Words.networkNoRouter : .clockHere).text)
            }
            HintText(text: Words.clockHelp.text)
        }
    }

    private var address: some View {
        line(.address) {
            HStack {
                TextField(Words.address.text, text: $model.draft.address)
                    .textFieldStyle(.roundedBorder).labelsHidden().monospacedDigit()
                    .accessibilityLabel(Words.address.text)
                Button(Words.addressNew.text) { model.draft.takeNewAddress() }
            }
            if model.draft.hasWrongAddress { WarningText(text: Words.addressWrong.text) } else if
                model.draft.hasUnusualAddress
            {
                WarningText(text: Words.addressUnusual.text)
            } else { HintText(text: Words.addressHelp.text) }
        }
    }

    private func delay(_ title: Words, _ range: ClosedRange<Int>, _ value: Binding<Int>) -> some View {
        HStack {
            Text(title.text)
            Spacer()
            MillisecondField(title: title.text, range: range, isLive: true, value: value)
        }
    }

    private func line(_ title: Words, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.text).font(.headline)
            content()
        }
    }
}
