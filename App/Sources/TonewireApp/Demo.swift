// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import AppKit
import SwiftUI
import Synchronization
import TonewireEngine

/// The app without a sound card, a network and the settings of the user. A release does not contain it.
///
///     Tonewire --demo                        begins like the first time
///     Tonewire --demo --scene noCable        already set up, and something is missing
///     Tonewire --demo --pictures <folder>    draws every page into a file, and shows nothing on the screen
///     Tonewire --demo --hidden <folder>      runs like the real one, but only writes what it would show. For
///                                            App/test.sh. The folder stands for the library of the user
enum Demo {
    static func run(_ arguments: [String]) -> Never {
        func value(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap {
                arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil
            }
        }
        if let folder = value("--pictures") {
            Pictures(URL(filePath: folder, directoryHint: .isDirectory)).draw()
        }
        if let folder = value("--hidden") {
            hide(URL(filePath: folder, directoryHint: .isDirectory), arguments)
        }
        let scene = value("--scene").flatMap(PretendedScene.init)
        let stage = Stage(scene ?? .green, isSetUp: scene != nil)
        Launch.run(AppDelegate(stage.model, only: nil, showsWindow: true))
    }

    private static func hide(_ folder: URL, _ arguments: [String]) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        let start = Launch.start(arguments)
        let only = OnlyOne(folder: folder, name: "org.tonewire.demo.\(folder.lastPathComponent)")
        guard case .goOn(let hadWindow) = only.claim(start) else {
            print("leave")
            exit(0)
        }
        let delegate = AppDelegate(
            Stage(.green, store: SetupStore(folder: folder)).model, only: only,
            showsWindow: start != .byLaunchd || hadWindow)
        delegate.says = { print($0) }
        Launch.run(delegate)
    }

    /// One app, and everything that it believes in.
    final class Stage {
        static let interfaces = [
            WiredInterface(id: "en7", title: "Ethernet", isConnected: true),
            WiredInterface(id: "en8", title: "USB 10/100/1000 LAN", isConnected: false),
        ]
        let model: AppModel
        private let player: Player

        init(
            _ scene: PretendedScene, isSetUp: Bool = true, channels: Int = 2, isLost: Bool = false,
            interfaces: [WiredInterface] = interfaces, store: SetupStore? = nil
        ) {
            let store =
                store
                ?? SetupStore(
                    folder: .temporaryDirectory.appending(path: "tonewire-demo-\(UUID().uuidString)"))
            if isLost {
                try? FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
                try? Data("?".utf8).write(to: store.folder.appending(path: "setup.json"))
            }
            let (card, network) = (PretendedCard(), PretendedNetwork())
            scene.begin(card, network)
            let engine = Engine(store: store, card: card, network: network)
            if isSetUp {
                try? engine.change(to: Setup(
                    id: 7, name: "Stage", channels: channels, interface: "en7", interfaceTitle: "Ethernet",
                    firstGroup: 0xEF45_0A01))
            }
            let memory = Memory()
            memory.hasAskedAboutLogin = isSetUp
            model = AppModel(engine, login: Login(), memory: memory) { interfaces }
            player = Player(card, isSilent: scene != .green)
        }
    }

    private final class Memory: AppMemory {
        var hasAskedAboutLogin = false
        var registeredVersion: String?
    }

    private final class Login: LoginItem {
        var state = LoginState.off
        func turnOn() { state = .on }
        func turnOff() { state = .off }
        func renew() {}
        func openSettings() {}
    }

    /// Something that looks like music in the bars. Nobody ever hears it: it goes to a card that does not
    /// exist.
    private nonisolated final class Player: Sendable {
        init(_ card: PretendedCard, isSilent: Bool) {
            let thread = Thread {
                let frames = 480
                var samples = [Float](repeating: 0, count: frames * 64)
                var time = 0.0
                while true {
                    time += Double(frames) / 48_000
                    for channel in 0..<64 {
                        let swing = 0.55 + 0.35 * sin(time * (2.1 + 0.37 * Double(channel))) * sin(time * 5.3)
                        for frame in 0..<frames {
                            samples[frame * 64 + channel] =
                                isSilent ? 0 : Float.random(in: -1...1) * Float(swing * swing)
                        }
                    }
                    samples.withUnsafeBufferPointer { samples in
                        card.give(samples, frames: frames, stride: 64)
                    }
                    usleep(UInt32(frames) * 1_000_000 / 48_000)
                }
            }
            thread.start()
        }
    }

    // MARK: - Pictures

    /// Draws the pages in a window that never comes onto the screen.
    private final class Pictures {
        private let folder: URL
        init(_ folder: URL) { self.folder = folder }

        func draw() -> Never {
            NSApplication.shared.setActivationPolicy(.prohibited)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var pages: [(name: String, stage: Stage, showsMore: Bool)] = [
                ("setup", Stage(.green, isSetUp: false), false),
                ("setup-more", Stage(.green, isSetUp: false), true),
                (
                    "setup-nothing-there",
                    Stage(.cardNotInstalled, isSetUp: false, isLost: true, interfaces: []), false
                ),
                ("login", Stage(.green, isSetUp: false), false), ("change", Stage(.green), true),
                ("status-green-8", Stage(.green, channels: 8), false),
                ("status-green-64", Stage(.green, channels: 64), false),
            ]
            pages += PretendedScene.allCases.map { ("status-\($0.rawValue)", Stage($0), false) }
            for page in pages { page.stage.model.engine.start() }
            // Some reasons only show when it is certain that they do not go away by themselves.
            let end = Date.now.addingTimeInterval(23)
            while Date.now < end {
                RunLoop.main.run(until: .now.addingTimeInterval(0.1))
                for page in pages {
                    page.stage.model.look(after: 0.1)
                    Task { await page.stage.model.searchInterfaces() }
                }
            }
            pages[3].stage.model.finish()
            pages[4].stage.model.beginChange()
            // With what the user learns before the card gets another name.
            pages[4].stage.model.draft.name = "Hall"
            for page in pages {
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    let view = RootView(model: page.stage.model, showsMore: page.showsMore)
                    draw(
                        view, "\(page.name)-\(appearance == .aqua ? "light" : "dark")",
                        NSAppearance(named: appearance))
                }
            }
            draw(HStack(spacing: 12) {
                ForEach([Light.green, .yellow, .orange(.preparing)], id: \.menuSymbol) {
                    Image(systemName: $0.menuSymbol).font(.system(size: 15))
                }
            }.padding(8), "menu-bar", NSAppearance(named: .aqua))
            exit(0)
        }

        private func draw(_ view: some View, _ name: String, _ appearance: NSAppearance?) {
            let hosting = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.titled],
                backing: .buffered,
                defer: true)
            window.appearance = appearance
            window.contentView = hosting
            RunLoop.main.run(until: .now.addingTimeInterval(0.2))
            window.setContentSize(hosting.fittingSize)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: .now.addingTimeInterval(0.1))
            guard let picture = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
            appearance?.performAsCurrentDrawingAppearance {
                if let context = NSGraphicsContext(bitmapImageRep: picture) {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    NSColor.windowBackgroundColor.setFill()
                    hosting.bounds.fill()
                    NSGraphicsContext.restoreGraphicsState()
                }
            }
            hosting.cacheDisplay(in: hosting.bounds, to: picture)
            try? picture.representation(using: .png, properties: [:])?.write(
                to: folder.appending(path: "\(name).png"))
        }
    }
}
#endif
