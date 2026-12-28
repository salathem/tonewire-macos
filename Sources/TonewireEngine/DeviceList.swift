// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Dispatch
import Synchronization
import TonewireAudio
import TonewireCore
import TonewireNet

/// Which devices there are. The audio system sometimes takes long to answer, and a window should never have
/// to wait for it. So this always gives the last answer, and asks for a new one behind it.
final class DeviceList: Sendable {
    private struct Content {
        var devices: [SoundDevice] = []
        var asked: Int64?
        var isAsking = false
    }

    private static let asksAgainAfter = 2 * FrameTime.second

    private let find: @Sendable () -> [AudioDeviceClock.Device]
    private let queue = DispatchQueue(label: "org.tonewire.devices", qos: .utility)
    private let content = Mutex(Content())

    init(_ find: @escaping @Sendable () -> [AudioDeviceClock.Device]) { self.find = find }

    var devices: [SoundDevice] {
        let now = HostClock.now
        let (devices, asks) = content.withLock { content in
            let isOld = content.asked.map { now - $0 >= Self.asksAgainAfter } ?? true
            let asks = isOld && !content.isAsking
            if asks { (content.asked, content.isAsking) = (now, true) }
            return (content.devices, asks)
        }
        if asks {
            queue.async { [self] in
                // Always in the same order. A list that changes while somebody chooses from it is no help.
                let new = find().map { SoundDevice(id: $0.uid, name: $0.name) }
                    .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
                content.withLock { ($0.devices, $0.isAsking) = (new, false) }
            }
        }
        return devices
    }
}
