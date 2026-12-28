// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AVFoundation
import CoreAudio
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// The real sound card, through Core Audio.
///
/// **It only ever opens the back of our own card, by its fixed UID.** It never lists other devices, and never
/// changes anything about them, also not which one is the usual one.
public final class TonewireCard: SoundCard {
    static let back = "org.tonewire.back"
    private static let bundle = "/Library/Audio/Plug-Ins/HAL/Tonewire.driver"
    /// What only our driver has: `tcfg` is a dictionary with `name` and `channels`, `tcli` a list of
    /// programs, and `tver` its version as a text. The back answers for the whole driver. Since version 2,
    /// `tclk` is a dictionary that says where its clock is, and with `ppm` in it, it can be led.
    private static let config: AudioObjectPropertySelector = 0x7463_6667
    private static let clients: AudioObjectPropertySelector = 0x7463_6C69
    private static let version: AudioObjectPropertySelector = 0x7476_6572
    private static let clock: AudioObjectPropertySelector = 0x7463_6C6B

    /// What macOS lets us do. Only a test has another one, because otherwise macOS would ask the user.
    struct Access: Sendable {
        var permission: @Sendable () -> CardState.Permission
        var ask: @Sendable (_ answered: @escaping @Sendable () -> Void) -> Void

        static let microphone = Access(
            permission: {
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: .granted
                case .notDetermined: .undecided
                default: .denied
                }
            }, ask: { answered in AVCaptureDevice.requestAccess(for: .audio) { _ in answered() } })
    }

    private struct Opened {
        let device: AudioObject
        let procedure: AudioDeviceIOProcID
        let channels: Int
        /// The audio system has begun anew since then.
        var isBroken = false
    }

    private final class Flag: Sendable {
        private let isSet = Atomic(false)
        func set() { isSet.store(true, ordering: .relaxed) }
        func take() -> Bool { isSet.exchange(false, ordering: .relaxed) }
    }

    /// What we listen to.
    private struct Attention {
        var system: [AudioObject.Listener] = []
        var device: (object: AudioObject, listeners: [AudioObject.Listener])?
    }

    private let access: Access
    // Data races: only the one thread that uses the card touches these three, see `SoundCard`.
    private nonisolated(unsafe) var opened: [CardSide: Opened] = [:]
    private nonisolated(unsafe) var attention = Attention()
    private nonisolated(unsafe) var changed: @Sendable () -> Void = {}
    /// According to Apple nothing from before is valid then, not even a listener.
    private let wasRestarted = Flag()
    private let toNetwork = BlockCounter()
    private let fromNetwork = BlockCounter()
    private let queue = DispatchQueue(label: "org.tonewire.card")

    public convenience init() { self.init(.microphone) }
    init(_ access: Access) { self.access = access }

    public func blocks(_ side: CardSide) -> Int { counter(side).value }
    private func counter(_ side: CardSide) -> BlockCounter { side == .toNetwork ? toNetwork : fromNetwork }

    /// The back is hidden, so it is in no list. But whoever knows its UID finds it.
    private static func find() -> AudioObject? {
        AudioObject.system.find(kAudioHardwarePropertyTranslateUIDToDevice, back)
    }

    // MARK: - Looking

    public func watch(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }

    public func look() -> CardState {
        if wasRestarted.take() {
            for side in CardSide.allCases { opened[side]?.isBroken = true }
            listen(to: nil)
            attention.system.forEach { $0.end() }
            attention.system = []
        }
        let device = Self.find()
        listen(to: device)
        return CardState(
            isInstalled: device != nil || FileManager.default.fileExists(atPath: Self.bundle),
            driver: device.map(Self.driver), permission: access.permission(),
            intact: Set(opened.filter { Self.isIntact($0.value, $0.key, device) }.keys),
            programs: device.map(Self.programs) ?? [])
    }

    /// If the driver does not say how many channels it has, the card itself does. Then at least that works.
    private static func driver(_ device: AudioObject) -> CardState.Driver {
        let config = device.thing(config) as? [String: Any]
        return CardState.Driver(
            name: config?["name"] as? String,
            channels: config?["channels"] as? Int ?? device.channels(kAudioObjectPropertyScopeInput),
            version: (device.thing(version) as? String).flatMap { Int($0) })
    }

    /// Only those at the card. Whoever is at the back, like this program, is not in the list.
    private static func programs(_ device: AudioObject) -> [Program] {
        let all = device.thing(clients) as? [[String: Any]] ?? []
        return all.compactMap { one in
            guard one["playing"] as? Bool == true, let process = one["pid"] as? Int32 else { return nil }
            return Program(process: process, bundle: one["bundle"] as? String)
        }.sorted { $0.process < $1.process }
    }

    private static func isIntact(_ opened: Opened, _ side: CardSide, _ device: AudioObject?) -> Bool {
        device == opened.device && !opened.isBroken
            && opened.device.value(kAudioDevicePropertyDeviceIsAlive) == 1
            && opened.device.channels(scope(side)) == opened.channels
    }

    /// As we see it from behind: what programs play comes in here.
    private static func scope(_ side: CardSide) -> AudioObjectPropertyScope {
        side == .toNetwork ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput
    }

    /// The number of the device changes when the driver is loaded anew.
    private func listen(to device: AudioObject?) {
        let (everywhere, inside) = (kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyScopeInput)
        let changed = changed
        if attention.system.isEmpty {
            let restarted: @Sendable () -> Void = { [wasRestarted] in
                wasRestarted.set()
                changed()
            }
            attention.system = [
                AudioObject.Listener(.system, kAudioHardwarePropertyDevices, everywhere, on: queue, changed),
                AudioObject.Listener(
                    .system, kAudioHardwarePropertyServiceRestarted, everywhere, on: queue, restarted),
            ].compactMap(\.self)
        }
        guard attention.device?.object != device else { return }
        attention.device?.listeners.forEach { $0.end() }
        attention.device = device.map { device in
            let all = [
                (Self.config, everywhere), (Self.clients, everywhere),
                (kAudioDevicePropertyDeviceIsAlive, everywhere),
                (kAudioDevicePropertyStreamConfiguration, inside),
            ]
            return (device, all.compactMap {
                AudioObject.Listener(device, $0.0, $0.1, on: queue, changed)
            })
        }
    }

    public func clock() -> CardSteering.Point? {
        guard let clock = Self.find()?.thing(Self.clock) as? [String: Any],
              let frame = clock["frame"] as? Int64, let ticks = clock["time"] as? Int64, ticks > 0
        else { return nil }
        return CardSteering.Point(frame: frame, time: HostClock.time(ofTicks: UInt64(ticks)))
    }

    // MARK: - Changing

    public func lead(_ millionths: Double) {
        Self.find()?.set(Self.clock, to: ["ppm": millionths] as CFDictionary)
    }

    public func askForPermission() { access.ask(changed) }

    public func configure(name: String?, channels: Int) {
        var config: [String: Any] = ["channels": channels]
        config["name"] = name
        Self.find()?.set(Self.config, to: config as CFDictionary)
    }

    public func open(channels: Int, frames: Int, into toNetwork: CardToNetwork) throws(CardFailure) {
        let sound = CardSound(into: toNetwork, counting: self.toNetwork)
        try open(.toNetwork, channels, frames, toNetwork.rate) { _, input, time, _, _ in
            sound.take(input, time)
        }
    }

    public func open(
        channels: Int, frames: Int, from fromNetwork: StreamInputs
    ) throws(CardFailure) {
        let sound = NetworkSound(from: fromNetwork, counting: self.fromNetwork)
        try open(.fromNetwork, channels, frames, fromNetwork.rate) { _, _, _, output, time in
            sound.fill(output, time)
        }
    }

    /// The block runs right on the real-time thread. It holds on to everything it needs, so even a last call
    /// that comes late does no harm.
    private func open(
        _ side: CardSide, _ channels: Int, _ frames: Int, _ rate: Double,
        _ block: @escaping AudioDeviceIOBlock
    ) throws(CardFailure) {
        close(side)
        guard let device = Self.find() else { throw CardFailure(kAudioHardwareBadDeviceError) }
        // Our driver has only this rate and this format. If macOS says anything else, it is still changing.
        let formats = device.formats(Self.scope(side))
        guard device.channels(Self.scope(side)) == channels,
              device.value(kAudioDevicePropertyNominalSampleRate, as: Float64.self) == rate,
              !formats.isEmpty, formats.allSatisfy(Self.isReadable)
        else { throw CardFailure() }

        // Only for this program: macOS must never take a card for us alone.
        AudioObject.system.set(kAudioHardwarePropertyHogModeIsAllowed, to: UInt32(0))
        if let range = device.value(kAudioDevicePropertyBufferFrameSizeRange, as: AudioValueRange.self) {
            let frames = min(max(Double(frames), range.mMinimum), range.mMaximum)
            // If that does not work, it stays as it is. That only costs some delay.
            device.set(kAudioDevicePropertyBufferFrameSize, to: UInt32(frames))
        }
        var procedure: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procedure, device.id, nil, block)
        guard status == noErr, let procedure else { throw CardFailure(status) }
        opened[side] = Opened(device: device, procedure: procedure, channels: channels)
        // Each of them only uses its own side. Whoever only gives sound must not take any either: otherwise
        // macOS would ask the user for the microphone.
        _ = device.switchOff(Self.scope(side == .toNetwork ? .fromNetwork : .toNetwork), for: procedure)
        let problem = AudioDeviceStart(device.id, procedure)
        guard problem == noErr else {
            close(side)
            throw CardFailure(problem)
        }
    }

    private static func isReadable(_ format: AudioStreamBasicDescription) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mBitsPerChannel == 32
            && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
    }

    public func close(_ side: CardSide) {
        guard let old = opened.removeValue(forKey: side) else { return }
        // Both report an error if the device has already gone. Then there is nothing left to do.
        _ = AudioDeviceStop(old.device.id, old.procedure)
        _ = AudioDeviceDestroyIOProcID(old.device.id, old.procedure)
    }
}
