// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

#if DEMO
import Synchronization
import TonewireAudio

/// Two pairs of headphones that do not exist. It writes down what would be heard.
public final class PretendedCue: Cue {
    struct Content {
        var devices = [
            SoundDevice(id: "one", name: "Headphones"), SoundDevice(id: "two", name: "Audio interface"),
        ]
        var chosen: String?
        var volume = CueVolume.usual
        var pressed: (source: CueSource, channel: NetworkChannel)?
        /// If it does not open, or only later.
        var failure: CueStatus?
        /// How often somebody has pressed, let go, and said that he still presses.
        var (presses, releases, signs) = (0, 0, 0)
    }

    private let content = Mutex(Content())

    public init(chosen: String? = nil) { content.withLock { $0.chosen = chosen } }

    var now: Content { content.withLock(\.self) }
    func change(_ change: (inout Content) -> Void) { content.withLock { change(&$0) } }

    public func press(_ source: CueSource, _ channel: NetworkChannel) {
        change { content in
            guard content.chosen != nil else { return }
            content.pressed = (source, channel)
            content.presses += 1
        }
    }

    public func release() {
        change { content in
            if content.pressed != nil { content.releases += 1 }
            content.pressed = nil
        }
    }

    public func keepAlive() { change { $0.signs += 1 } }

    public var devices: [SoundDevice] { now.devices }
    public var chosen: String? { now.chosen }

    public func choose(_ id: String?) {
        change { content in
            if id != content.chosen { content.volume = CueVolume.usual }
            (content.chosen, content.pressed) = (id, nil)
        }
    }

    public var volume: Double {
        get { now.volume }
        set {
            change { $0.volume = min(max(newValue, CueVolume.range.lowerBound), CueVolume.range.upperBound) }
        }
    }

    public var status: CueStatus {
        let now = now
        guard let chosen = now.chosen else { return .noDevice }
        guard now.devices.contains(where: { $0.id == chosen }) else { return .missing }
        return now.pressed == nil ? .silent : now.failure ?? .playing
    }
}
#endif
