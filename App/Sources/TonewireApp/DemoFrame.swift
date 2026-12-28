// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import AppKit
import SwiftUI
import TonewireEngine

/// The two pictures for the page of the project. They show the real window with a frame around it, as it
/// stands on a screen. What it shows does not exist.
extension DemoPictures {
    static func drawForProject(_ folder: URL) -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // All of them are wide enough that their names can be read.
        let two = [("Mixer", 4), ("Drums", 4)]
        let small = Demo.Stage(
            .green, channels: 8, incoming: two.map(\.0), listensWith: "one", name: "MacBook", announcing: two)
        let eight = (1...4).map { "Stage \($0)" } + ["Drums", "Keys", "Vocals", "Playback"]
        let large = Demo.Stage(
            .green, channels: 64, incoming: eight, listensWith: "two", name: "MacBook",
            announcing: eight.map { ($0, 8) })
        let stages = [small, large]
        for stage in stages { stage.model.engine.start() }
        // Until all of them send and nobody has to wait for anything any more.
        let end = Date.now.addingTimeInterval(20)
        while Date.now < end, stages.contains(where: { !$0.isAllGreen }) {
            RunLoop.main.run(until: .now.addingTimeInterval(0.1))
            for stage in stages { stage.model.look(after: 0.1) }
        }
        for stage in stages {
            guard stage.isAllGreen else {
                print("FAILED: not everything is green")
                exit(1)
            }
            let channels = stage.model.engine.setup?.channels ?? 0
            stage.model.board.show([
                .sending: levels(channels, 3), .receiving: levels(stage.usedInputs, 8),
            ])
        }
        draw(
            Framed(model: small.model), folder.appending(path: "8-channels-light.png"),
            NSAppearance(named: .aqua), isBare: true)
        draw(
            Framed(model: large.model), folder.appending(path: "64-channels-dark.png"),
            NSAppearance(named: .darkAqua), isBare: true)
        exit(0)
    }

    /// Like music: some are loud, some nearly silent, and one is at the limit. Always the same ones.
    private static func levels(_ count: Int, _ seed: Int) -> [Double] {
        let some = [
            0.72, 0.81, 0.55, 0.62, 0.34, 0.47, 0.96, 0.68, 0.76, 0.6, 0.29, 0.41, 0.83, 0.52, 0.44, 0.65,
        ]
        return (0..<count).map { some[($0 * 7 + $0 / 16 * 3 + seed) % some.count] }
    }
}

extension Demo.Stage {
    fileprivate var isAllGreen: Bool {
        model.sending.lamp == .green && model.sending.reason == nil && model.receiving.lamp == .green
            && model.report.incoming.allSatisfy { $0.state == .playing }
    }

    /// Only these have a level.
    fileprivate var usedInputs: Int { model.report.incoming.map(\.stream.inputs.upperBound).max() ?? 0 }
}

/// A window as macOS draws it, but without any screen.
private struct Framed: View {
    let model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { number in
                    Circle().fill(color(number)).frame(width: 14, height: 14)
                }
                Spacer()
            }
            .padding(.horizontal, 11)
            .frame(height: 32)
            .overlay { Text(verbatim: "Tonewire").font(.system(size: 13, weight: .bold)) }
            RootView(model: model).environment(\.detailsPlace, .inside)
        }
        .frame(width: Look.windowWidth(model.engine.setup?.channels ?? 2))
        .background(Color(Look.window))
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(scheme == .dark ? 0.25 : 0.12), lineWidth: 0.5)
        }
        // Downwards: whoever draws a view into a picture gets its shadow upside down.
        .shadow(color: .black.opacity(0.28), radius: 14, y: -8)
        // The shadow must end before the picture does.
        .padding(EdgeInsets(top: 36, leading: 44, bottom: 52, trailing: 44))
    }

    private func color(_ number: Int) -> Color {
        func part(_ shift: Int) -> Double { Double(number >> shift & 0xFF) / 255 }
        return Color(red: part(16), green: part(8), blue: part(0))
    }
}
#endif
