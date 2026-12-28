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
        if isThisOne {
            // The new one waits until this one has gone.
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            configuration.arguments = [Launch.afterwards]
            _ = try await NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL, configuration: configuration)
        }
        try await service.unregister()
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
    /// The device that gives us the clock, and the networks that get it from us.
    var clockDevice: String? { get set }
    var clockDeviceName: String? { get set }
    var clockNetworks: Set<String> { get set }
}

final class UserMemory: AppMemory {
    private let defaults = UserDefaults.standard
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
    var clockNetworks: Set<String> {
        get { Set(defaults.stringArray(forKey: "clockNetworks") ?? []) }
        set { store(newValue.sorted(), "clockNetworks") }
    }

    private func store(_ value: Any?, _ key: String) {
        defaults.set(value, forKey: key)
        // Perhaps the next one takes over in a moment, and it should already know.
        defaults.synchronize()
    }
}
