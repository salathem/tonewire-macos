// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Dispatch
import Synchronization
import TonewireCore
import TonewireNet

/// Reads how fast a sound card really runs, so that a network without a clock can run as fast as this card
/// (SPEC section 7). Then nothing has to be converted between the two.
///
/// It plays silence into the card and changes nothing about it. Which one is up to the user: nobody chooses
/// one by itself. If the card goes, nothing falls silent: everything goes on with the clock of the computer
/// until it is back.
///
/// ```swift
/// let device = AudioDeviceClock(uid: storedUID)      // `nil`: none
/// device.start()
/// // For a network clock of our own, and for our own streams as long as there is no network clock:
/// let leader = NetworkClockLeader(interface: "en7", permit: watch.permit, pace: device)
/// let sender = StreamSender(interface: "en7", permit: watch.permit, clock: watch.clock, pace: device)
/// // To choose from:
/// for card in AudioDeviceClock.devices { print(card.name) }
/// device.choose(card.uid)                            // and store it
/// ```
public final class AudioDeviceClock: PaceSource, Sendable {
    public struct Device: Hashable, Codable, Sendable {
        /// Stays the same when the card is unplugged and comes back. Store this one.
        public let uid: String
        /// For people.
        public let name: String

        public init(uid: String, name: String) {
            self.uid = uid
            self.name = name
        }
    }

    public enum Status: Equatable, Sendable {
        /// Nobody has chosen a card.
        case off
        /// The card is not there. As soon as it is, it goes on by itself.
        case missing
        /// It takes four seconds until its speed is known.
        case measuring
        /// So many millionths faster than the clock of this computer.
        case following(millionths: Double)
        /// It does not work for now, with the number of Core Audio. It keeps trying.
        case problem(Int32)
    }

    private struct Content {
        var chosen: String?
        var isRunning = false
        var status = Status.off
    }

    /// Only used on `queue`.
    private final class Desk: @unchecked Sendable {
        var uid: String?
        var device: (any OpenOutput)?
        var beats = Beats()
        var estimator: PaceEstimator?
        var nextAttempt: Int64 = 0
        var looked: Int64 = 0
        /// When the last pair came.
        var last: Int64 = 0
        var status = Status.off
        var timer: (any DispatchSourceTimer)?

        func close() {
            device?.close()
            (device, estimator) = (nil, nil)
            // What still comes from the old one must not be mixed with the new one.
            beats = Beats()
        }
    }

    private static let tryAgainAfter = 2 * FrameTime.second
    private static let lookAgainAfter = FrameTime.second / 4
    /// If no block comes for so long, the card no longer runs, whatever it says.
    private static let silentFor = FrameTime.second

    private let devices: any OutputDevices
    private let queue = DispatchQueue(label: "org.tonewire.pace", qos: .userInitiated)
    private let desk = Desk()
    private let content: Mutex<Content>
    /// Not a number: nobody knows. A real-time thread may read it.
    private let value = Atomic(Double.nan)

    /// Sound cards that one can follow: those with an output and a crystal of their own.
    public static var devices: [Device] { SystemOutputDevices().all(for: .pace) }

    /// - Parameter uid: The card that was chosen the last time. `nil`: none.
    public convenience init(uid: String? = nil) { self.init(uid: uid, SystemOutputDevices()) }

    init(uid: String?, _ devices: any OutputDevices) {
        self.devices = devices
        content = Mutex(Content(chosen: uid))
    }

    deinit {
        desk.timer?.cancel()
        desk.close()
    }

    // MARK: - From any thread

    /// So much faster than the clock of this computer. `nil`: nobody knows at the moment.
    public var speed: Double? {
        let speed = value.load(ordering: .relaxed)
        return speed.isNaN ? nil : speed
    }

    public var status: Status { content.withLock(\.status) }
    public var chosen: String? { content.withLock(\.chosen) }

    /// Another card, or none. The old one is let go at once, and nothing that is known about it is ever shown
    /// as if it belonged to the new one. The same one again changes nothing.
    public func choose(_ uid: String?) {
        let isNew = content.withLock { content in
            guard uid != content.chosen else { return false }
            (content.chosen, content.status) = (uid, content.isRunning && uid != nil ? .measuring : .off)
            value.store(.nan, ordering: .relaxed)
            return true
        }
        guard isNew else { return }
        queue.async { [weak self] in self?.work() }
    }

    /// Returns at once.
    public func start() {
        let isNew = content.withLock { content in
            defer { content.isRunning = true }
            return !content.isRunning
        }
        guard isNew else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.work() }
            desk.timer = timer
            timer.resume()
        }
    }

    /// When it returns, the card is no longer in use. The choice stays.
    public func stop() {
        content.withLock { $0.isRunning = false }
        queue.sync {
            desk.timer?.cancel()
            desk.timer = nil
            work()
        }
    }

    // MARK: - On the queue

    private func work() {
        let now = HostClock.now
        let wanted = content.withLock { $0.isRunning ? $0.chosen : nil }
        if wanted != desk.uid {
            desk.close()
            (desk.uid, desk.nextAttempt) = (wanted, 0)
        }
        if let uid = wanted {
            if desk.device == nil, now >= desk.nextAttempt { open(uid, now) }
            if desk.device != nil { read(now) }
        } else {
            desk.status = .off
        }
        content.withLock { content in
            // Somebody has chosen another one in the meantime. This is still about the old one.
            guard (content.isRunning ? content.chosen : nil) == wanted else { return }
            value.store(desk.estimator?.speed ?? .nan, ordering: .relaxed)
            content.status = desk.status
        }
    }

    private func open(_ uid: String, _ now: Int64) {
        desk.nextAttempt = now + Self.tryAgainAfter
        do throws(OutputFailure) {
            let beats = desk.beats
            desk.device = try devices.open(uid, for: .pace) { _ in beats }
            (desk.status, desk.looked, desk.last) = (.measuring, 0, now)
        } catch {
            desk.status = error == .missing ? .missing : .problem(error.number)
        }
    }

    private func read(_ now: Int64) {
        if now - desk.looked >= Self.lookAgainAfter {
            desk.looked = now
            guard let rate = desk.device?.rate else { return lose(now) }
            // The same card runs differently at another rate. So nothing that was measured before counts any
            // more.
            if desk.estimator?.rate != rate {
                desk.estimator = PaceEstimator(rate: rate)
                while desk.beats.next() != nil {}
            }
        }
        while let (frame, time) = desk.beats.next() {
            desk.last = now
            desk.estimator?.take(frame: frame, time: time)
        }
        guard now - desk.last < Self.silentFor else { return lose(now) }
        desk.status = desk.estimator?.speed.map { .following(millionths: $0 * 1e6) } ?? .measuring
    }

    /// Unplugged, asleep, or taken by somebody else. It tries again, from the beginning.
    private func lose(_ now: Int64) {
        desk.close()
        (desk.status, desk.nextAttempt) = (.missing, now + Self.tryAgainAfter)
    }
}

/// What sets the pace right now, in this order: another clock of the network, the sound card that the user
/// has chosen, and this computer. To show it to the user.
public enum CurrentPace: Equatable, Sendable {
    /// Another device leads. A sound card does not matter as long as it does.
    case network(PTPClock)
    case device
    case computer

    public init(
        clock: NetworkClock.Status, leader: NetworkClockLeader.Status = .off,
        device: AudioDeviceClock.Status = .off
    ) {
        if case .following(let name) = clock, leader != .leading(name) {
            self = .network(name)
        } else if case .following = device {
            self = .device
        } else {
            self = .computer
        }
    }
}
