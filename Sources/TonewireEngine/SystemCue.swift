// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import TonewireAudio
import TonewireNet

/// The real one, through a `CuePlayer`. Until somebody has chosen a device and presses, it opens nothing.
public final class SystemCue: Cue {
    private let player: CuePlayer
    private let list: DeviceList

    public convenience init() { self.init(CuePlayer(), DeviceList { CuePlayer.devices }) }

    /// Only tests give anything else.
    init(_ player: CuePlayer, _ list: DeviceList) { (self.player, self.list) = (player, list) }

    // MARK: - For the window

    public func press(_ source: CueSource, _ channel: NetworkChannel) {
        player.press(source == .sent ? .sent : .received, channel)
    }

    public func release() { player.release() }
    public func keepAlive() { player.keepAlive() }
    public var devices: [SoundDevice] { list.devices }
    public var chosen: String? { player.chosen }
    public func choose(_ id: String?) { player.choose(id) }

    public var volume: Double {
        get { player.volume }
        set { player.volume = newValue }
    }

    public var status: CueStatus {
        switch player.status {
        case .off: .noDevice
        case .ready: .silent
        case .opening: .waiting
        case .hearing: .playing
        case .missing: .missing
        case .inUse: .taken
        case .problem(let number): .failed(number)
        }
    }

    // MARK: - For the engine

    @Sendable func tap(_ source: any BlockSource, slot: Int) -> any BlockSource {
        player.tap(source, slot: slot)
    }

    @Sendable func tap(_ sink: any BlockSink) -> any BlockSink { player.tap(sink) }
}
