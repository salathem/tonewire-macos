// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import SwiftUI
import TonewireEngine

/// What this program is, which one, and from whom. The only place that names the version.
struct AboutView: View {
    let model: AppModel
    /// Only pictures have another one: they are not drawn by an app with an icon.
    var icon = NSApp.applicationIconImage

    var body: some View {
        VStack(spacing: 6) {
            if let icon { Image(nsImage: icon).resizable().frame(width: 72, height: 72).accessibilityHidden(true) }
            Text(verbatim: "Tonewire").font(.title2.bold())
            VStack(spacing: 2) {
                Text(Words.aboutVersion.with(AppModel.shortVersion, AppModel.version))
                Text(model.report.cardVersion.map { Words.aboutCard.with($0) } ?? Words.aboutNoCard.text)
            }
            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            if let way = model.report.way {
                // The reason is for whoever has to search for it. It means nothing to all others.
                Text(Self.text(way)).font(.caption).foregroundStyle(.secondary).help(Engine.reason(way))
            }
            Text(Words.aboutText.text).padding(.top, 6)
            VStack(spacing: 4) {
                link("tonewire.org", AppModel.site)
                link(Words.aboutSource.text, AppModel.source)
            }
            .padding(.top, 2)
            VStack(spacing: 1) {
                Text(verbatim: "Copyright 2026 The Tonewire authors")
                Text(Words.aboutLicense.text)
            }
            .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            if model.diary != nil {
                Button(Words.aboutDiary.text) { model.showDiary() }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.quiet).padding(.top, 4)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(EdgeInsets(top: 14, leading: 24, bottom: 18, trailing: 24))
        .frame(width: 290)
    }

    static func text(_ way: SoundWay) -> String {
        switch way {
        case .shared: Words.aboutShared.text
        case .microphone(.olderCard): Words.aboutOlderCard.text
        case .microphone(.chosen): Words.aboutChosen.text
        case .microphone: Words.aboutMicrophone.text
        }
    }

    private func link(_ text: String, _ url: URL) -> some View {
        Button(text) { model.open(url) }.buttonStyle(.link).help(url.absoluteString)
    }
}
