// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Dispatch
import Synchronization
import TonewireCore
import TonewireNet

/// Lets somebody hear a single channel for a moment, to find out what it is and whether it sounds right.
///
/// **It is only heard as long as somebody presses.** If the window does not say every half second that this
/// is still so (`keepAlive`), it falls silent by itself, for example because letting go got lost. The same
/// happens when the computer sleeps.
///
/// **Sending and receiving never notice it.** All that they do for it is to copy one channel into a memory
/// that is always there. If the card hangs or is unplugged, only this here is silent.
///
/// It plays into headphones, so it begins and ends with a fade, starts quietly and never gets closer than 6
/// dB to full level (SPEC section 9).
///
/// ```swift
/// let cue = CuePlayer(uid: storedUID)                     // `nil`: nobody has chosen a card
/// sender.begin(stream, from: cue.tap(source, slot: 0))    // instead of `source`
/// let receiver = StreamReceiver(interface: "en7", streams: streams, sink: cue.tap(sink))
/// // While somebody presses the headphones under a channel:
/// cue.press(.sent, NetworkChannel(slot: 0, channel: 3)!)
/// cue.keepAlive()                                         // at least five times per second
/// cue.release()
/// ```
public final class CuePlayer: Sendable {
    public typealias Device = AudioDeviceClock.Device

    public enum Source: Hashable, Sendable {
        /// What goes out into the network.
        case sent
        /// What comes from there.
        case received
    }

    public enum Status: Equatable, Sendable {
        /// Nobody has chosen a card, so nothing can be heard.
        case off
        /// A card is chosen, and nobody presses.
        case ready
        /// Somebody presses, and nothing is heard yet. The first time, the card has to be opened. It also
        /// stays so if nothing is being sent or received at all.
        case opening
        case hearing(Source, NetworkChannel)
        /// The card is not there. It never takes another one instead.
        case missing
        /// Another program has the card for itself alone.
        case inUse
        /// The card does not open, with the number of Core Audio.
        case problem(Int32)
    }

    /// How loud it can be, in decibels below full level, and what is usual.
    public static let volumes = -60.0...0
    public static let usualVolume = -20.0

    private struct Content {
        var chosen: String?
        var volume = CuePlayer.usualVolume
        var isOpen = false
        var trouble: Status?
    }

    /// Only used on `queue`. If the card hangs, only this queue waits for it.
    private final class Desk: @unchecked Sendable {
        var uid: String?
        var device: (any OpenOutput)?
        var voice: CueVoice?
        var rate = 0.0
        var nextAttempt: Int64 = 0
        var looked: Int64 = 0
        /// When the last block came, and how many there were by then.
        var last: (time: Int64, blocks: Int) = (0, 0)
        /// When somebody last wanted to hear something.
        var needed: Int64 = 0
        var timer: (any DispatchSourceTimer)?
        var isHurried = false

        /// Without `cuts` it fades out before.
        func close(cuts: Bool = false) {
            guard let device else { return }
            if !cuts, let voice {
                voice.end()
                // Not for long, if the card does not ask for anything any more.
                for _ in 0..<80 where !voice.isOver { usleep(5000) }
            }
            device.close()
            (self.device, voice) = (nil, nil)
        }
    }

    private static let tryAgainAfter = 2 * FrameTime.second
    private static let lookAgainAfter = FrameTime.second / 4
    /// After that, other programs have the card for themselves again.
    private static let letsGoAfter = 5 * FrameTime.second
    /// If a card says that it runs but asks for nothing, it is tried again.
    private static let stuckAfter = FrameTime.second

    private let devices: any OutputDevices
    private let wishes: CueWishes
    /// See `CueWishes.feeds`. For tests.
    let feeds = (0..<CueWishes.feeds).map { _ in CueFeed() }
    private let queue = DispatchQueue(label: "org.tonewire.cue", qos: .userInitiated)
    private let desk = Desk()
    private let content: Mutex<Content>

    /// Cards that one can listen with. The one of Tonewire is not among them.
    public static var devices: [Device] { SystemOutputDevices().all(for: .listening) }

    /// - Parameters:
    ///   - uid: The card that was chosen the last time. `nil`: none. It never chooses one by itself.
    ///   - volume: How loud it was the last time.
    public convenience init(uid: String? = nil, volume: Double = usualVolume) {
        self.init(uid: uid, SystemOutputDevices())
        self.volume = volume
    }

    init(uid: String?, _ devices: any OutputDevices, wishes: CueWishes = CueWishes()) {
        self.devices = devices
        self.wishes = wishes
        content = Mutex(Content(chosen: uid))
        // So the status says from the beginning whether the card is there.
        queue.async { [weak self] in self?.work() }
    }

    deinit {
        wishes.release()
        // Not here: if the card hangs, nobody should have to wait for it.
        queue.async { [desk, wishes] in
            desk.timer?.cancel()
            desk.close()
            wishes.isListening.store(false, ordering: .relaxed)
        }
    }

    // MARK: - From any thread. None of this ever waits for the card.

    public var chosen: String? { content.withLock(\.chosen) }

    /// Another card, or none. It is silent until somebody presses again, and as quiet as at first: nobody
    /// knows how loud the other one is.
    public func choose(_ uid: String?) {
        guard uid != chosen else { return }
        wishes.release()
        volume = Self.usualVolume
        content.withLock { ($0.chosen, $0.trouble) = (uid, nil) }
        queue.async { [weak self] in self?.work() }
    }

    /// In decibels, see `volumes`. Louder it gets only slowly.
    public var volume: Double {
        get { content.withLock(\.volume) }
        set {
            guard newValue.isFinite else { return }
            let new = min(max(newValue, Self.volumes.lowerBound), Self.volumes.upperBound)
            content.withLock { $0.volume = new }
            wishes.volume.store(Float(pow(10, new / 20)), ordering: .relaxed)
        }
    }

    /// From now on this channel is heard, and no other one. Without a chosen card nothing happens.
    public func press(_ source: Source, _ channel: NetworkChannel) {
        guard chosen != nil else { return }
        wishes.press(CueWishes.number(source, channel))
        queue.async { [weak self] in
            // Perhaps it has only just looked and found nothing. Whoever presses should not have to wait for
            // that.
            if self?.desk.device == nil { self?.desk.nextAttempt = 0 }
            self?.work()
        }
    }

    /// Silent, with a short fade.
    public func release() { wishes.release() }

    /// Somebody still presses. Call it at least five times per second as long as that is so.
    public func keepAlive() { wishes.keepAlive() }

    public var status: Status {
        let content = content.withLock(\.self)
        if content.chosen == nil { return .off }
        if let trouble = content.trouble { return trouble }
        guard wishes.wish != CueWishes.nothing else { return .ready }
        guard content.isOpen, let heard = CueWishes.meaning(of: wishes.heard.load(ordering: .relaxed))
        else { return .opening }
        return .hearing(heard.source, heard.channel)
    }

    // MARK: - Between the network and the card

    /// Gives the sound of a stream that is sent, exactly like `source`. Every stream needs one of its own.
    public func tap(_ source: any BlockSource, slot: Int) -> any BlockSource {
        TappedSource(source: source, slot: slot, wishes: wishes, feed: feeds[0])
    }

    /// Takes the sound that is received, exactly like `sink`.
    public func tap(_ sink: any BlockSink) -> any BlockSink {
        TappedSink(sink: sink, wishes: wishes, feeds: feeds)
    }

    private struct TappedSource: BlockSource {
        let source: any BlockSource
        let slot: Int
        let wishes: CueWishes
        let feed: CueFeed

        func fill(_ block: borrowing OutgoingBlock) -> Bool {
            let hasSound = source.fill(block)
            guard wishes.isListening.load(ordering: .relaxed) else { return hasSound }
            let number = wishes.tapped.load(ordering: .relaxed)
            guard let wanted = CueWishes.meaning(of: number), wanted.source == .sent else {
                feed.note(at: block.time, nil)
                return hasSound
            }
            guard wanted.channel.slot == slot else { return hasSound }
            // What a source leaves behind without having any sound does not go out either.
            let samples = hasSound ? block.samples(of: wanted.channel.channel) : nil
            feed.note(at: block.time, samples.flatMap { UnsafePointer($0.baseAddress) })
            wishes.answer(number, into: 0)
            return hasSound
        }
    }

    private struct TappedSink: BlockSink {
        let sink: any BlockSink
        let wishes: CueWishes
        let feeds: [CueFeed]

        func take(_ block: borrowing SoundBlock) {
            sink.take(block)
            let place = 1 + block.timeline
            guard wishes.isListening.load(ordering: .relaxed), feeds.indices.contains(place) else { return }
            let number = wishes.tapped.load(ordering: .relaxed)
            // The others stay ready, so somebody who presses there next does not have to wait.
            guard let wanted = CueWishes.meaning(of: number), wanted.source == .received,
                  block.contains(wanted.channel.slot)
            else { return feeds[place].note(at: block.time, nil) }
            feeds[place].note(
                at: block.time, block.sound(in: wanted.channel.slot, channel: wanted.channel.channel))
            wishes.answer(number, into: place)
        }
    }

    // MARK: - On the queue

    private func work() {
        let now = HostClock.now
        let wanted = chosen
        if wanted != desk.uid {
            close()
            (desk.uid, desk.nextAttempt) = (wanted, 0)
        }
        let isNeeded = wanted != nil && wishes.wish != CueWishes.nothing
        if isNeeded { desk.needed = now }
        if let device = desk.device, now - desk.looked >= Self.lookAgainAfter {
            desk.looked = now
            let blocks = desk.voice?.blocks.load(ordering: .relaxed) ?? 0
            if blocks != desk.last.blocks { desk.last = (now, blocks) }
            // With another rate everything has to be calculated anew.
            if device.rate != desk.rate || now - desk.last.time >= Self.stuckAfter {
                close(cuts: true)
                desk.nextAttempt = now + Self.lookAgainAfter
            }
        }
        if desk.device == nil, now >= desk.nextAttempt, let wanted {
            if isNeeded { open(wanted, now) } else { lookFor(wanted, now) }
        }
        if desk.device != nil, now - desk.needed >= Self.letsGoAfter { close() }
        comeBack(isHurried: desk.device != nil || isNeeded, wanted != nil)
    }

    /// Nobody presses, so nothing is opened. It only looks whether the card is there, for the window.
    private func lookFor(_ uid: String, _ now: Int64) {
        desk.nextAttempt = now + Self.tryAgainAfter
        let isThere = devices.all(for: .listening).contains { $0.uid == uid }
        say(isThere ? nil : .missing, about: uid)
    }

    /// Often as long as a card is open, and otherwise every two seconds. Without a card there is nothing to
    /// do.
    private func comeBack(isHurried: Bool, _ hasCard: Bool) {
        guard hasCard else {
            desk.timer?.cancel()
            return desk.timer = nil
        }
        guard desk.timer == nil || desk.isHurried != isHurried else { return }
        desk.isHurried = isHurried
        desk.timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let pause = DispatchTimeInterval.milliseconds(isHurried ? 50 : 2000)
        let leeway = DispatchTimeInterval.milliseconds(isHurried ? 10 : 200)
        timer.schedule(deadline: .now() + pause, repeating: pause, leeway: leeway)
        timer.setEventHandler { [weak self] in self?.work() }
        desk.timer = timer
        timer.resume()
    }

    private func open(_ uid: String, _ now: Int64) {
        desk.nextAttempt = now + Self.tryAgainAfter
        do throws(OutputFailure) {
            var (rate, voice) = (0.0, nil as CueVoice?)
            wishes.tapped.store(CueWishes.nothing, ordering: .relaxed)
            desk.device = try devices.open(uid, for: .listening) { [wishes, feeds] found in
                (rate, voice) = (found, CueVoice(rate: found, wishes, feeds))
                return voice
            }
            (desk.voice, desk.rate, desk.looked, desk.last) = (voice, rate, now, (HostClock.now, 0))
            wishes.isListening.store(true, ordering: .relaxed)
            content.withLock { $0.isOpen = true }
            say(nil, about: uid)
        } catch {
            let trouble: Status = switch error {
            case .missing: .missing
            case .inUse: .inUse
            default: .problem(error.number)
            }
            say(trouble, about: uid)
        }
    }

    /// Opening a card may take long. If somebody has chosen another one in the meantime, this is not about
    /// that one.
    private func say(_ trouble: Status?, about uid: String) {
        content.withLock { content in
            if content.chosen == uid { content.trouble = trouble }
        }
    }

    private func close(cuts: Bool = false) {
        guard desk.device != nil else { return }
        desk.close(cuts: cuts)
        wishes.isListening.store(false, ordering: .relaxed)
        wishes.heard.store(CueWishes.nothing, ordering: .relaxed)
        content.withLock { $0.isOpen = false }
    }
}
