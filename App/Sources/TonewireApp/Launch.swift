// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import TonewireEngine

/// How the app begins. It decides first who may send at all, and only then opens anything.
public enum Launch {
    /// macOS starts it like this at login, see `App/org.tonewire.mac.agent.plist`.
    static let byLaunchd = "--agent"
    static let afterwards = "--afterwards"
    /// The one before begins anew. Nobody should notice more of it than necessary.
    static let again = "--again"
    /// The one before has just ended, but macOS may not know that yet.
    private static let breath: UInt32 = 700_000

    public static func run() -> Never {
        let arguments = CommandLine.arguments
        #if DEMO
        if arguments.contains("--demo") { Demo.run(arguments) }
        #endif
        let start = start(arguments)
        let store = SetupStore.usual
        let only = OnlyOne(folder: store.folder)
        let login = LaunchAgent(isThisOne: start == .byLaunchd)
        guard case .goOn(let hadWindow) = only.claim(start) else { exit(0) }
        let showsWindow = showsWindow(arguments, hadWindow: hadWindow)
        // After a crash macOS only starts the one again that it has started itself.
        let isAgain = arguments.contains(again)
        if isAgain { usleep(breath) }
        if start == .byHand || isAgain, login.state == .on,
            only.leave(to: LaunchAgent.start, hasWindow: showsWindow)
        {
            exit(0)
        }
        let diary = Diary.usual
        diary.write("Tonewire \(AppModel.shortVersion) (\(AppModel.version)) begins, \(word(arguments))")
        let memory = UserMemory()
        let desk = SystemDesk(
            device: memory.clockDevice, networks: store.loadNetworks(clocks: memory.clockNetworks),
            asksFirst: memory.asksFirst, left: store.takeLeft()
        ) { try store.save($0) }
        let cue = SystemCue()
        let engine = Engine(
            store: store, desk: desk, cue: cue, diary: diary, usesMicrophone: memory.usesMicrophone)
        let model = AppModel(engine, login: login, memory: memory, cue: cue, desk: desk, diary: diary)
        let delegate = AppDelegate(model, only: only, showsWindow: showsWindow)
        delegate.leaves = { store.leave(desk.left) }
        run(delegate)
    }

    static func start(_ arguments: [String]) -> OnlyOne.Start {
        if arguments.contains(byLaunchd) { return .byLaunchd }
        return arguments.contains(afterwards) || arguments.contains(again) ? .afterwards : .byHand
    }

    /// Only whoever opens the app wants to see it. If it begins by itself, everything stays as it was.
    static func showsWindow(_ arguments: [String], hadWindow: Bool) -> Bool {
        hadWindow || !arguments.contains(byLaunchd) && !arguments.contains(again)
    }

    private static func word(_ arguments: [String]) -> String {
        arguments.contains(byLaunchd) ? "started by macOS"
            : arguments.contains(again) ? "after a restart of its own" : "opened by hand"
    }

    /// `policy`: usually it is not in the Dock.
    static func run(
        _ delegate: AppDelegate, _ policy: NSApplication.ActivationPolicy = .accessory
    ) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(policy)
        // The application itself does not hold on to it.
        withExtendedLifetime(delegate) {
            app.delegate = delegate
            app.run()
        }
        exit(0)
    }
}
