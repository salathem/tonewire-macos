// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import ServiceManagement

/// Whether macOS starts the app at login, and again after a crash.
protocol LoginItem {
    var state: LoginState { get }
    /// macOS then starts the app at once, a second time. That one takes over, see `OnlyOne`.
    func turnOn() throws
    /// macOS then ends the one that it has started, and that may be the one that calls this. Somebody has to
    /// go on.
    func turnOff() async throws
    /// After an update macOS may refuse to start the new program until it is told about it.
    func renew() async throws
    /// Shows the place where the user can allow it.
    func openSettings()
    /// Begins the whole program once more. The new one waits until this one has gone, so this one has to end
    /// right after that. If it throws, nothing has happened, and this one goes on.
    func startAgain() async throws
}

enum LoginState { case off, on, needsApproval }

/// The real one: `App/org.tonewire.mac.agent.plist` in the bundle of the app.
struct LaunchAgent: LoginItem {
    /// macOS has started this program, not somebody by hand.
    let isThisOne: Bool

    private static let label = "org.tonewire.mac.agent"
    private var service: SMAppService { .agent(plistName: "\(Self.label).plist") }

    /// Starts the one that macOS knows, now and not only at the next login. `false`: that does not work.
    static func start() -> Bool {
        let tool = Process()
        tool.executableURL = URL(filePath: "/bin/launchctl")
        tool.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
        (tool.standardOutput, tool.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        do { try tool.run() } catch { return false }
        tool.waitUntilExit()
        return tool.terminationStatus == 0
    }

    var state: LoginState {
        switch service.status {
        case .enabled: .on
        case .requiresApproval: .needsApproval
        default: .off
        }
    }

    func turnOn() throws { try service.register() }

    func turnOff() async throws {
        // The new one waits until this one has gone.
        if isThisOne { try await open(Launch.afterwards) }
        try await service.unregister()
    }

    /// If macOS starts the app at login, the new one hands over to that one, see `Launch`. So it still begins
    /// again after a crash.
    func startAgain() async throws { try await open(Launch.again) }

    private func open(_ argument: String) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [argument]
        // Perhaps somebody is in the middle of a concert. Only whoever had the window open gets it again.
        configuration.activates = argument != Launch.again
        configuration.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL, configuration: configuration)
    }

    func renew() async throws {
        // If macOS has started this one, it knows it.
        guard !isThisOne else { return }
        try? await service.unregister()
        try service.register()
    }

    func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// What the app remembers besides the setup.
protocol AppMemory: AnyObject {
    var hasAskedAboutLogin: Bool { get set }
    /// The version of the app that macOS knows. After an update it wants to be told again.
    var registeredVersion: String? { get set }
    /// Some program has already played into the card. So nobody has to learn any more how that works.
    var hasEverPlayed: Bool { get set }
    /// With what somebody has listened to a single channel the last time, and how loud.
    var cueDevice: String? { get set }
    var cueDeviceName: String? { get set }
    var cueVolume: Double? { get set }
    /// The device that gives us the clock.
    var clockDevice: String? { get set }
    var clockDeviceName: String? { get set }
    /// Whether somebody is asked before sound goes out in a new network. **If nobody can read it, it asks.**
    var asksFirst: Bool { get set }
    /// The sound should come through the microphone, as before version 0.4.0. There is no switch for it in the
    /// window, because nobody needs it who does not want to compare both ways:
    /// `defaults write org.tonewire.mac usesMicrophone -bool true`, and then restart Tonewire.
    var usesMicrophone: Bool { get }
}

final class UserMemory: AppMemory {
    private let defaults: UserDefaults
    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    var asksFirst: Bool {
        get { defaults.object(forKey: "asksFirst") as? Bool ?? true }
        set { store(newValue, "asksFirst") }
    }
    var usesMicrophone: Bool { defaults.bool(forKey: "usesMicrophone") }
    var hasAskedAboutLogin: Bool {
        get { defaults.bool(forKey: "hasAskedAboutLogin") }
        set { store(newValue, "hasAskedAboutLogin") }
    }
    var hasEverPlayed: Bool {
        get { defaults.bool(forKey: "hasEverPlayed") }
        set { store(newValue, "hasEverPlayed") }
    }
    var registeredVersion: String? {
        get { defaults.string(forKey: "registeredVersion") }
        set { store(newValue, "registeredVersion") }
    }
    var cueDevice: String? {
        get { defaults.string(forKey: "cueDevice") }
        set { store(newValue, "cueDevice") }
    }
    var cueDeviceName: String? {
        get { defaults.string(forKey: "cueDeviceName") }
        set { store(newValue, "cueDeviceName") }
    }
    var cueVolume: Double? {
        get { defaults.object(forKey: "cueVolume") as? Double }
        set { store(newValue, "cueVolume") }
    }
    var clockDevice: String? {
        get { defaults.string(forKey: "clockDevice") }
        set { store(newValue, "clockDevice") }
    }
    var clockDeviceName: String? {
        get { defaults.string(forKey: "clockDeviceName") }
        set { store(newValue, "clockDeviceName") }
    }
    /// Which networks get the clock from us. Only version 0.3.0 has stored that here.
    var clockNetworks: Set<String> { Set(defaults.stringArray(forKey: "clockNetworks") ?? []) }

    private func store(_ value: Any?, _ key: String) {
        defaults.set(value, forKey: key)
        // Perhaps the next one takes over in a moment, and it should already know.
        defaults.synchronize()
    }
}
