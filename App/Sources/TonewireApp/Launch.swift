// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import TonewireEngine

/// How the app begins. It decides first who may send at all, and only then opens anything.
public enum Launch {
    /// macOS starts it like this at login, see `App/org.tonewire.mac.agent.plist`.
    static let byLaunchd = "--agent"
    static let afterwards = "--afterwards"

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
        // After a crash macOS only starts the one again that it has started itself.
        if start == .byHand, login.state == .on, only.leave(to: LaunchAgent.start) { exit(0) }
        let memory = UserMemory()
        let clocks = SystemClocks(device: memory.clockDevice, networks: memory.clockNetworks)
        let cue = SystemCue()
        let engine = Engine(store: store, clocks: clocks, cue: cue)
        let model = AppModel(engine, login: login, memory: memory, cue: cue, desk: clocks)
        run(AppDelegate(model, only: only, showsWindow: start != .byLaunchd || hadWindow))
    }

    static func start(_ arguments: [String]) -> OnlyOne.Start {
        arguments.contains(byLaunchd) ? .byLaunchd : arguments.contains(afterwards) ? .afterwards : .byHand
    }

    static func run(_ delegate: AppDelegate) -> Never {
        let app = NSApplication.shared
        // Not in the Dock.
        app.setActivationPolicy(.accessory)
        // The application itself does not hold on to it.
        withExtendedLifetime(delegate) {
            app.delegate = delegate
            app.run()
        }
        exit(0)
    }
}
