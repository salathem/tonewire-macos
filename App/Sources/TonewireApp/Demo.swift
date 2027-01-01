// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import AppKit
import SwiftUI
import Synchronization
import TonewireCore
import TonewireEngine

/// The app without a sound card, a network and the settings of the user. A release does not contain it.
///
///     Tonewire --demo                        begins like the first time
///     Tonewire --demo --scene noCable        already set up, and something is missing
///     Tonewire --demo --channels 32          already set up, and several streams come in
///     Tonewire --demo --channels 32 --network new      the same, in a network where nobody has answered yet
///                                   --network cable    without a router
///                                   --network refused  somebody has said no
///                                   --network address  the cable is in, but there is no address
///                                   --dock             and in the Dock, for tools that only see such apps
///     Tonewire --demo --pictures <folder>    draws every page into a file, and shows nothing on the screen
///     Tonewire --demo --project <folder>     draws the two pictures for the page of the project
///     Tonewire --demo --menu <folder>        draws only the menu of the icon and "About Tonewire"
///     Tonewire --demo --clicks <folder>      clicks through every page by itself. Nobody sees it
///     Tonewire --demo --load                 says how much work the window is, with 2 and with 64 channels
///     Tonewire --demo --hidden <folder>      runs like the real one, but only writes what it would show. For
///                                            App/test.sh. The folder stands for the library of the user
enum Demo {
    static func run(_ arguments: [String]) -> Never {
        func value(_ name: String) -> String? {
            arguments.firstIndex(of: name).flatMap {
                arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil
            }
        }
        if let folder = value("--clicks") {
            DemoClicks.run(URL(filePath: folder, directoryHint: .isDirectory))
        }
        if arguments.contains("--load") { DemoClicks.measureLoad() }
        if let folder = value("--pictures") {
            DemoPictures.run(URL(filePath: folder, directoryHint: .isDirectory))
        }
        if let folder = value("--menu") {
            DemoPictures.drawMenu(URL(filePath: folder, directoryHint: .isDirectory))
        }
        if let folder = value("--project") {
            DemoPictures.drawForProject(URL(filePath: folder, directoryHint: .isDirectory))
        }
        if let folder = value("--hidden") {
            hide(URL(filePath: folder, directoryHint: .isDirectory), arguments)
        }
        let scene = value("--scene").flatMap(PretendedScene.init)
        let channels = value("--channels").flatMap { Int($0) }
        let place = value("--network")
        let stage = Stage(
            scene ?? (place == "address" ? .noCable : .green), isSetUp: scene != nil || channels != nil,
            channels: channels ?? 2,
            incoming: channels == nil
                ? [] : ["Monitor mix", "Choir", "Click", "Old recorder", "Large stage"],
            listensWith: channels == nil ? nil : "one",
            at: place.map { $0 == "cable" ? PretendedDesk.withoutRouter : PretendedDesk.new })
        if place == "refused" { stage.desk.answer(sends: false) }
        if place == "address" { stage.desk.loseAddress() }
        // Everything that somebody could want to see in the settings.
        stage.desk.know(PretendedDesk.many)
        stage.desk.loseOther()
        stage.desk.takesTimeToMeasure()
        // For whoever clicks and wants to know why something opens or closes.
        stage.model.tellsAboutDetails = { fputs("\(Mouse.now) \($0)\n", stderr) }
        let delegate = AppDelegate(stage.model, only: nil, showsWindow: true)
        delegate.iconSymbol = { $0.isFine ? "theatermasks.fill" : "theatermasks" }
        // Some tools only see programs that are in the Dock.
        Launch.run(delegate, arguments.contains("--dock") ? .regular : .accessory)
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
            showsWindow: Launch.showsWindow(arguments, hadWindow: hadWindow))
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
        let card = PretendedCard()
        let network = PretendedNetwork()
        let login = Login()
        let cue: PretendedCue
        let desk = PretendedDesk()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("org.tonewire.demo.\(UUID().uuidString)"))
        /// What the app wanted to show outside of its window.
        let shown = Shown()
        private let player: Player

        init(
            _ scene: PretendedScene, isSetUp: Bool = true, channels: Int = 2, isLost: Bool = false,
            interfaces: [WiredInterface] = interfaces, store: SetupStore? = nil, sends: Bool = true,
            incoming: [String] = [], listensWith device: String? = nil, at place: KnownNetwork? = nil,
            name: String = "Stage", announcing streams: [(name: String, channels: Int)] = []
        ) {
            cue = PretendedCue()
            let store =
                store
                ?? SetupStore(
                    folder: .temporaryDirectory.appending(path: "tonewire-demo-\(UUID().uuidString)"))
            if isLost {
                try? FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
                try? Data("?".utf8).write(to: store.folder.appending(path: "setup.json"))
            }
            scene.begin(card, network)
            if let place { desk.move(to: place) }
            for (i, stream) in streams.enumerated() {
                network.announce(stream.name, "239.69.42.\(i + 1)", channels: stream.channels)
            }
            let engine = Engine(store: store, card: card, network: network, desk: desk)
            if [.reconnecting, .gaveUp].contains(scene) {
                engine.pretendTrouble(isOver: scene == .gaveUp)
            }
            if isSetUp {
                try? engine.change(to: Setup(
                    id: 7, name: name, channels: channels, interface: "en7", interfaceTitle: "Ethernet",
                    firstGroup: 0xEF45_0A01, sends: sends))
                if scene == .noInterface {
                    let other = WiredInterface(id: "en11", title: "USB 10/100/1000 LAN", isConnected: true)
                    let more = WiredInterface(id: "en4", title: "Ethernet 2", isConnected: false)
                    engine.pretendMissing(
                        MissingAdapter(title: "Ethernet", others: [other, more], suggestion: other))
                }
                for name in incoming { PretendedScene.choose(name, in: engine, network) }
            }
            let memory = Memory()
            memory.hasAskedAboutLogin = isSetUp
            memory.cueDevice = device
            // Neither the clipboard of the user nor his screen changes.
            model = AppModel(
                engine, login: login, memory: memory, cue: cue, desk: desk,
                diary: Diary(folder: store.folder), findInterfaces: { interfaces },
                pasteboard: pasteboard,
                show: { [shown] in shown.urls.append($0) })
            model.reveal = { [shown] in shown.urls.append($0) }
            player = Player(card, isSilent: scene != .green)
        }
    }

    final class Shown { var urls: [URL] = [] }

    private final class Memory: AppMemory {
        var hasAskedAboutLogin = false
        var registeredVersion: String?
        var hasEverPlayed = false
        var cueDevice, cueDeviceName: String?
        var cueVolume: Double?
        var clockDevice, clockDeviceName: String?
        var asksFirst = true
        var usesMicrophone = false
    }

    final class Login: LoginItem {
        var state = LoginState.off
        func turnOn() { state = .on }
        func turnOff() { state = .off }
        func renew() {}
        func openSettings() {}
        func startAgain() { restarts += 1 }
        private(set) var restarts = 0
    }

    /// Something that looks like music in the bars. Nobody ever hears it: it goes to a card that does not
    /// exist. The bars only show the highest sample. So one per block and channel is enough, and it costs
    /// nearly nothing.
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
                        samples[channel] = isSilent ? 0 : Float(swing * swing)
                    }
                    samples.withUnsafeBufferPointer { samples in
                        card.give(samples, frames: frames, stride: 64)
                    }
                    card.takeNothing()
                    usleep(UInt32(frames) * 1_000_000 / 48_000)
                }
            }
            thread.start()
        }
    }
}
#endif
