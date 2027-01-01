// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import AppKit
import SwiftUI
import TonewireEngine

/// Draws every page in a window that never comes onto the screen.
enum DemoPictures {
    static func run(_ folder: URL) -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        typealias Stage = Demo.Stage
        let everything = ["Monitor mix", "Choir", "Click", "Old recorder"]
        let some = ["Monitor mix", "Click", "Old recorder"]
        let eight = everything + (1...4).map { "Extra \($0)" }
        var pages: [(name: String, stage: Stage, showsMore: Bool)] = [
            ("setup", Stage(.green, isSetUp: false), false),
            ("setup-more", Stage(.green, isSetUp: false), true),
            (
                "setup-nothing-there",
                Stage(.cardNotInstalled, isSetUp: false, isLost: true, interfaces: []), false
            ),
            ("login", Stage(.green, isSetUp: false), false),
            ("change", Stage(.green, channels: 16, incoming: everything), true),
            ("choice", Stage(.green, channels: 16, incoming: ["Monitor mix"]), false),
            ("choice-by-hand", Stage(.green, channels: 4, incoming: ["Monitor mix"]), true),
            ("choice-nothing", Stage(.noCable), false),
            ("status-2", Stage(.green, channels: 2, incoming: ["Click"], listensWith: "one"), false),
            ("status-8", Stage(.green, channels: 8, listensWith: "one"), false),
            ("status-8-incoming", Stage(.green, channels: 8, incoming: some, listensWith: "one"), false),
            (
                "status-16-incoming", Stage(.green, channels: 16, incoming: everything, listensWith: "two"),
                false
            ),
            ("status-64-incoming", Stage(.green, channels: 64, incoming: eight, listensWith: "two"), false),
            ("status-8-hint", Stage(.green, channels: 8), false),
            ("change-clock", Stage(.green, channels: 8), false),
            ("change-more", Stage(.green, channels: 16, incoming: everything), true),
            ("status-8-asking", Stage(.green, channels: 8, incoming: some, at: PretendedDesk.new), false),
            ("status-64-asking", Stage(.green, channels: 64, incoming: eight, at: PretendedDesk.new), false),
            ("status-8-refused", Stage(.green, channels: 8, incoming: some, at: PretendedDesk.new), false),
            ("status-64-refused", Stage(.green, channels: 64, incoming: eight, at: PretendedDesk.new), false),
            ("status-8-measuring", Stage(.green, channels: 8), false),
            ("status-8-no-address", Stage(.noCable, channels: 8, incoming: some), false),
            ("details-no-address", Stage(.noCable, channels: 8, incoming: some), false),
            ("details-asking", Stage(.green, channels: 8, at: PretendedDesk.withoutRouter), false),
            ("details-refused", Stage(.green, channels: 8, at: PretendedDesk.new), false),
            ("networks", Stage(.green, channels: 8, at: PretendedDesk.new), false),
            ("status-off", Stage(.green, channels: 8, sends: false, incoming: ["Monitor mix"]), false),
            ("details-own", Stage(.green, channels: 8), false),
            ("details-incoming", Stage(.green, channels: 8, incoming: some), false),
            ("details-reason", Stage(.green, channels: 8, incoming: some), false),
            ("details-microphone", Stage(.microphoneDenied, channels: 2), false),
            ("status-2-adapter", Stage(.noInterface, channels: 2), false),
            ("status-64-adapter", Stage(.noInterface, channels: 64, incoming: eight), false),
        ]
        // Some reasons only show when it is certain that they do not go away by themselves.
        var isTooHigh = draw(pages, after: 6, folder)
        pages = PretendedScene.allCases.map { ("status-\($0.rawValue)", Stage($0), false) }
        if draw(pages, after: 23, folder) { isTooHigh = true }
        draw(HStack(spacing: 12) {
            ForEach([Light.green, .yellow, .orange(.preparing)], id: \.menuSymbol) {
                Image(systemName: $0.menuSymbol).font(.system(size: 15))
            }
        }.padding(8), folder.appending(path: "menu-bar.png"), NSAppearance(named: .aqua))
        if isTooHigh { print("A page does not fit on a small screen") }
        exit(isTooHigh ? 1 : 0)
    }

    /// The entries are the real ones, but drawn by us: macOS only shows a menu on a screen.
    static func drawMenu(_ folder: URL) -> Never {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stage = Demo.Stage(.green, channels: 8)
        stage.model.engine.start()
        RunLoop.main.run(until: .now.addingTimeInterval(3))
        stage.model.look(after: 0)
        let menu = NSMenu()
        AppDelegate(stage.model, only: nil, showsWindow: false).fill(menu)
        let list = VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(menu.items.enumerated()), id: \.offset) { _, item in
                if item.isSeparatorItem { Divider() } else {
                    HStack(spacing: 6) {
                        Text(verbatim: item.state == .on ? "✓" : " ").frame(width: 12)
                        Text(item.title).foregroundStyle(item.action == nil ? .secondary : .primary)
                    }
                }
            }
        }
        draw(list.font(.system(size: 13)).padding(10).frame(width: 260), folder.appending(path: "menu.png"),
            NSAppearance(named: .aqua))
        let icon = Bundle.main.url(forResource: "Tonewire", withExtension: "icns").flatMap(NSImage.init)
        draw(AboutView(model: stage.model, icon: icon), folder.appending(path: "about.png"),
            NSAppearance(named: .aqua))
        exit(0)
    }

    /// Only a few at a time: somebody may be using this computer for something else. `true`: one of them is
    /// too high.
    private static func draw(
        _ pages: [(name: String, stage: Demo.Stage, showsMore: Bool)], after seconds: Double, _ folder: URL
    ) -> Bool {
        var isTooHigh = false
        for first in stride(from: 0, to: pages.count, by: 8) {
            let some = pages[first..<min(first + 8, pages.count)]
            for page in some {
                // The engine needs a moment for that.
                if page.name.contains("refused") { page.stage.desk.answer(sends: false) }
                if page.name.contains("no-address") { page.stage.desk.loseAddress() }
                page.stage.model.engine.start()
                if page.name.hasPrefix("choice") { page.stage.model.beginChoice() }
            }
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end {
                RunLoop.main.run(until: .now.addingTimeInterval(0.1))
                for page in some {
                    page.stage.model.look(after: 0.1)
                    Task { await page.stage.model.searchInterfaces() }
                }
            }
            for page in some {
                prepare(page.name, page.stage.model, page.stage.desk)
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    let view = RootView(model: page.stage.model, showsMore: page.showsMore)
                        .environment(\.detailsPlace, .inside)
                    let shade = appearance == .aqua ? "light" : "dark"
                    let height = draw(
                        view, folder.appending(path: "\(page.name)-\(shade).png"),
                        NSAppearance(named: appearance))
                    guard appearance == .aqua else { continue }
                    print("\(Int(height))\t\(page.name)")
                    if height > Look.highestPage { isTooHigh = true }
                }
                page.stage.model.engine.stop()
            }
        }
        return isTooHigh
    }

    /// What somebody would have clicked before.
    private static func prepare(_ name: String, _ model: AppModel, _ desk: PretendedDesk) {
        switch name {
        case "login": model.finish()
        case "change":
            model.beginChange()
            // With what the user learns before the card gets another name, and too few channels.
            model.draft.name = "Hall"
            model.draft.channels = 4
        case "status-8-hint": model.press(.sending, 1)
        case "change-clock":
            model.beginChange()
            (model.clockDevice, model.givesClock) = ("two", true)
        case "choice-by-hand": model.chooseByHand()
        case "change-more":
            model.beginChange()
            model.draft.name = "Hall"
            model.draft.channels = 4
        case "details-refused", "details-asking", "details-no-address": model.details = .side(.sending)
        case "status-8-measuring":
            desk.loseOther()
            desk.takesTimeToMeasure()
            desk.nameDevice("A very long name of an interface")
            model.beginChange()
            model.clockDevice = "two"
            model.apply()
        case "networks":
            desk.know(PretendedDesk.many)
            model.beginNetworks()
        case "status-8-incoming": model.press(.receiving, 2)
        case "status-64-incoming": model.press(.receiving, 3)
        case "details-own": model.click(.own(0))
        case "details-incoming": model.click(.incoming(0))
        case "details-reason": model.details = .side(.receiving)
        case "details-microphone": model.details = .side(.sending)
        default: break
        }
    }

    /// It says how high the page is.
    @discardableResult
    static func draw(
        _ view: some View, _ file: URL, _ appearance: NSAppearance?, isBare: Bool = false
    ) -> Double {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: hosting.fittingSize), styleMask: [.titled],
            backing: .buffered, defer: true)
        window.appearance = appearance
        window.contentView = hosting
        RunLoop.main.run(until: .now.addingTimeInterval(0.2))
        window.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: .now.addingTimeInterval(0.1))
        guard let picture = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return 0 }
        appearance?.performAsCurrentDrawingAppearance {
            // Around a frame there is nothing.
            if !isBare, let context = NSGraphicsContext(bitmapImageRep: picture) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                Look.window.setFill()
                hosting.bounds.fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        hosting.cacheDisplay(in: hosting.bounds, to: picture)
        try? picture.representation(using: .png, properties: [:])?.write(to: file)
        return hosting.bounds.height
    }
}
#endif
