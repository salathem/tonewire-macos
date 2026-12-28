// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireEngine

/// The one window.
struct RootView: View {
    @Bindable var model: AppModel
    /// Only pictures begin with the hidden parts open.
    var showsMore = false

    var body: some View {
        Group {
            switch model.page {
            case .setup(let isFirst):
                SetupPage(model: model, isFirst: isFirst, showsMore: showsMore).id(isFirst)
                    .frame(width: Look.pageWidth)
            case .loginQuestion: LoginPage(model: model).frame(width: Look.pageWidth)
            case .status: StatusPage(model: model)
            case .choice: ChoicePage(model: model, showsByHand: showsMore).frame(width: Look.pageWidth)
            case .networks: NetworksPage(model: model).frame(width: Look.pageWidth)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(Look.window))
        .alert(Words.changeTitle.text, isPresented: showsInterruption) {
            Button(Words.changeButton.text) { model.apply() }
            Button(Words.cancel.text, role: .cancel) {}
        } message: { Text(interruption.map(Self.text) ?? "") }
        .alert(removal.map { Words.removeTitle.with($0.name) } ?? "", isPresented: showsRemoval) {
            Button(Words.removeButton.text) { if let removal { model.remove(removal) } }
            Button(Words.cancel.text, role: .cancel) {}
        } message: { Text(Words.removeText.with(model.programs)) }
        .alert(Words.notSavedTitle.text, isPresented: shows(.notSaved)) {
            Button(Words.ok.text) {}
        } message: { Text(Words.notSavedText.text) }
        .alert(Words.endsTitle.text, isPresented: shows(.endsSending)) {
            Button(Words.changeButton.text) { model.applyNetworks() }
            Button(Words.cancel.text, role: .cancel) {}
        } message: { Text(Words.endsText.text) }
        .alert(Words.clockNotGivenTitle.text, isPresented: shows(.clockNotGiven)) {
            Button(Words.ok.text) {}
        } message: { Text(Words.clockNotGivenText.text) }
        .alert(Words.loginApproveTitle.text, isPresented: shows(.loginNeedsApproval)) {
            Button(Words.openSystemSettings.text) { model.openLoginSettings() }
            Button(Words.cancel.text, role: .cancel) {}
        } message: { Text(Words.loginApproveText.text) }
        .alert(Words.loginFailedTitle.text, isPresented: shows(.loginFailed)) {
            Button(Words.openSystemSettings.text) { model.openLoginSettings() }
            Button(Words.cancel.text, role: .cancel) {}
        } message: { Text(Words.loginFailedText.text) }
    }

    private var interruption: Interruption? {
        if case .interrupts(let interruption) = model.notice { interruption } else { nil }
    }

    private var showsInterruption: Binding<Bool> {
        Binding { interruption != nil } set: { if !$0, interruption != nil { model.notice = nil } }
    }

    static func text(_ interruption: Interruption) -> String {
        switch interruption {
        case .moment: Words.changeMoment.text
        case .seconds(let seconds): Words.changeSeconds.with(seconds)
        }
    }

    private var removal: IncomingStream? {
        if case .remove(let stream) = model.notice { stream } else { nil }
    }

    private var showsRemoval: Binding<Bool> {
        Binding { removal != nil } set: { if !$0, removal != nil { model.notice = nil } }
    }

    private func shows(_ notice: AppModel.Notice) -> Binding<Bool> {
        Binding { model.notice == notice } set: { if !$0, model.notice == notice { model.notice = nil } }
    }
}

/// Once, after the first setup.
struct LoginPage: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "power").font(.system(size: 40, weight: .medium)).foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(Words.loginTitle.text).font(.title2.bold())
            Text(Words.loginText.text).foregroundStyle(.secondary)
            HStack {
                Button(Words.loginNo.text) { model.answerLogin(false) }
                Button(Words.loginYes.text) { model.answerLogin(true) }.keyboardShortcut(.defaultAction)
            }
            .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
    }
}
