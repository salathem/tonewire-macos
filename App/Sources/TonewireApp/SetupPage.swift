// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireEngine

/// Everything that can be set, on one page. The first time, and when somebody wants to change it.
struct SetupPage: View {
    @Bindable var model: AppModel
    let isFirst: Bool
    @State private var showsMore: Bool

    init(model: AppModel, isFirst: Bool, showsMore: Bool = false) {
        (self.model, self.isFirst) = (model, isFirst)
        _showsMore = State(initialValue: showsMore)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(isFirst ? Words.setupTitle.text : Words.setupChangeTitle.text).font(.title2.bold())
                if isFirst { hint(.setupIntro) }
                if isFirst, model.hasLostSetup { warning(.setupLost) }
                if !model.report.hasCard { warning(.setupCardMissing) }
            }

            line(.name) {
                TextField(Words.name.text, text: $model.draft.name).textFieldStyle(.roundedBorder)
                    .labelsHidden()
                if let warning = model.nameWarning { self.warning(warning) } else { hint(.nameHelp) }
            }
            line(.channels) {
                Picker(Words.channels.text, selection: $model.draft.channels) {
                    ForEach(model.draft.sizes, id: \.self) { Text(Words.channelCount.with($0)).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            line(.interface) {
                if model.draft.interfaces.isEmpty { warning(.interfaceNone) } else {
                    Picker(Words.interface.text, selection: $model.draft.interface) {
                        if model.draft.interface == nil {
                            Text(Words.interfaceChoose.text).tag(WiredInterface.ID?.none)
                        }
                        ForEach(model.draft.interfaces) { one in
                            Text(
                                (one.isConnected ? Words.interfaceConnected : .interfaceNotConnected).with(
                                    one.title)
                            )
                            .tag(WiredInterface.ID?.some(one.id))
                        }
                    }
                    .labelsHidden()
                }
                hint(.interfaceHelp)
            }
            if !isFirst { Toggle(Words.startsAtLogin.text, isOn: $model.startsAtLogin) }

            DisclosureGroup(isExpanded: $showsMore) {
                line(.address) {
                    HStack {
                        TextField(Words.address.text, text: $model.draft.address)
                            .textFieldStyle(.roundedBorder).labelsHidden().monospacedDigit()
                        Button(Words.addressNew.text) { model.draft.takeNewAddress() }
                    }
                    if model.draft.hasWrongAddress {
                        warning(.addressWrong)
                    } else if model.draft.hasUnusualAddress {
                        warning(.addressUnusual)
                    } else { hint(.addressHelp) }
                }
                .padding(.top, 8)
            } label: {
                Text(Words.more.text)
            }

            if isFirst { hint(.setupMicrophone) }
            HStack {
                Spacer()
                if !isFirst {
                    Button(Words.cancel.text) { model.cancelChange() }.keyboardShortcut(.cancelAction)
                }
                Button(Words.done.text) { model.finish() }.keyboardShortcut(.defaultAction)
                    .disabled(model.draft.setup == nil)
            }
        }
        .padding(24)
        .task {
            // Somebody may plug in the cable only now.
            while !Task.isCancelled {
                await model.searchInterfaces()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // A wrong address must not hide.
        .onChange(of: model.draft.hasWrongAddress) { if $1 { showsMore = true } }
    }

    private func line(_ title: Words, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.text).font(.headline)
            content()
        }
    }

    private func hint(_ words: Words) -> some View {
        Text(words.text).font(.callout).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
    }

    private func warning(_ words: Words) -> some View { warning(words.text) }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").font(.callout)
            .symbolRenderingMode(.multicolor).fixedSize(horizontal: false, vertical: true)
    }
}
