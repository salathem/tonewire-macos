// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreAudio
import Darwin
import Synchronization
import TonewireCore
import TonewireNet

/// One millisecond after the other of a single channel, from the thread that sends or receives to the card
/// that somebody listens with. **Whoever writes never waits and never notices whether anybody reads.** If
/// nobody does, the newest blocks get lost, and nothing else happens.
final class CueFeed: Sendable {
    static let frames = SendClock.frames
    private static let size = 128

    // Data races: the writer only touches what lies behind `written`, the reader only what lies before it.
    private nonisolated(unsafe) let sound = UnsafeMutablePointer<Float>.allocate(capacity: size * frames)
    private nonisolated(unsafe) let times = UnsafeMutablePointer<Int64>.allocate(capacity: size)
    /// Whether there is any sound in it.
    private nonisolated(unsafe) let isFilled = UnsafeMutablePointer<Bool>.allocate(capacity: size)
    /// Only used behind the gate.
    private nonisolated(unsafe) let last = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let gate = Gate()
    private let readers = Gate()
    private let written = Atomic(0)
    private let taken = Atomic(0)

    init() {
        sound.initialize(repeating: 0, count: Self.size * Self.frames)
        times.initialize(repeating: 0, count: Self.size)
        isFilled.initialize(repeating: false, count: Self.size)
        last.initialize(to: .min)
    }

    deinit {
        sound.deallocate()
        times.deallocate()
        isFilled.deallocate()
        last.deallocate()
    }

    /// The first block for this time counts. `samples` `nil`: silence, so that the reader keeps its place.
    func note(at time: Int64, _ samples: UnsafePointer<Float>?) {
        guard gate.enter() else { return }
        defer { gate.leave() }
        let count = written.load(ordering: .relaxed)
        guard time != last.pointee, count - taken.load(ordering: .acquiring) < Self.size else { return }
        last.pointee = time
        let place = count % Self.size
        (times[place], isFilled[place]) = (time, samples != nil)
        if let samples { (sound + place * Self.frames).update(from: samples, count: Self.frames) }
        written.store(count + 1, ordering: .releasing)
    }

    /// Only from the thread of the card. If a card that was just closed calls one last time, the new one goes
    /// first.
    func readAll(_ take: (_ time: Int64, _ samples: UnsafePointer<Float>?) -> Void) {
        guard readers.enter() else { return }
        defer { readers.leave() }
        var count = taken.load(ordering: .relaxed)
        let end = written.load(ordering: .acquiring)
        while count < end {
            let place = count % Self.size
            take(times[place], isFilled[place] ? UnsafePointer(sound + place * Self.frames) : nil)
            count += 1
            taken.store(count, ordering: .releasing)
        }
    }
}

/// What the window, the threads of the network and the thread of the card tell each other. Everything in it
/// is a single number, so nobody ever waits for anybody.
final class CueWishes: Sendable {
    /// After so long without a sign of life, somebody may have let go without telling us.
    static let patience = FrameTime.second / 2
    static let nothing = 0

    /// Which channel somebody wants to hear. 1 to 64: one that is sent, 65 to 128: one that was received.
    private let wanted = Atomic(CueWishes.nothing)
    /// Which one is copied. It changes only when nothing of the one before is heard any more.
    let tapped = Atomic(CueWishes.nothing)
    /// Whoever copies it says into which `CueFeed`, see `answer`.
    private let answered = Atomic(0)
    /// Which one is heard right now, for the window.
    let heard = Atomic(CueWishes.nothing)
    /// A card is running. Otherwise nobody has to copy anything.
    let isListening = Atomic(false)
    /// In ticks of a clock that also goes on while the computer sleeps. So after sleep it is always silent.
    private let sign = Atomic<UInt64>(0)
    /// How loud, as a factor.
    let volume = Atomic(Float(0.1))
    /// Only tests give another one.
    private let ticks: @Sendable () -> UInt64

    init(ticks: @escaping @Sendable () -> UInt64 = { mach_continuous_time() }) { self.ticks = ticks }

    static func number(_ source: CuePlayer.Source, _ channel: NetworkChannel) -> Int {
        1 + (source == .sent ? 0 : NetworkChannel.count) + channel.index
    }

    static func meaning(of number: Int) -> (source: CuePlayer.Source, channel: NetworkChannel)? {
        guard number > 0, number <= 2 * NetworkChannel.count,
              let channel = NetworkChannel((number - 1) % NetworkChannel.count)
        else { return nil }
        return (number <= NetworkChannel.count ? .sent : .received, channel)
    }

    /// What is sent has a time of its own, and so has every timeline of the `Receiver`. If two of them went
    /// into the same feed, there would be a gap with every block. So each has its own one, and all of them
    /// are always ready.
    static let feeds = 1 + Receiver.slots

    /// This channel is copied into that feed now.
    func answer(_ number: Int, into feed: Int) {
        answered.store(number * Self.feeds + feed, ordering: .relaxed)
    }

    /// Where this channel is copied to. `nil`: nobody has it.
    func feed(of number: Int) -> Int? {
        let answer = answered.load(ordering: .relaxed)
        return number != Self.nothing && answer / Self.feeds == number ? answer % Self.feeds : nil
    }

    /// Copy this one from now on.
    func tap(_ number: Int) {
        answered.store(0, ordering: .relaxed)
        tapped.store(number, ordering: .relaxed)
    }

    var wish: Int { wanted.load(ordering: .relaxed) }

    func press(_ number: Int) {
        sign.store(ticks(), ordering: .relaxed)
        // Whoever sees the wish also sees the sign. Otherwise it would look as if nobody had pressed for
        // long.
        wanted.store(number, ordering: .releasing)
    }

    func release() { wanted.store(Self.nothing, ordering: .relaxed) }

    /// Only as long as somebody presses. A sign that comes too late does not wake anything up again.
    func keepAlive() {
        guard wish != Self.nothing else { return }
        sign.store(ticks(), ordering: .relaxed)
    }

    /// From the thread of the card. If there was no sign of life, nobody wants anything any more.
    func wishNow() -> Int {
        let wish = wanted.load(ordering: .acquiring)
        guard wish != Self.nothing else { return wish }
        let passed = ticks() &- sign.load(ordering: .relaxed)
        // A sign that has only just come may even lie a little ahead.
        guard Int64(bitPattern: passed) > 0, HostClock.time(ofTicks: passed) > Self.patience
        else { return wish }
        _ = wanted.compareExchange(expected: wish, desired: Self.nothing, ordering: .relaxed)
        return Self.nothing
    }
}

/// Never lets anything through that is closer than 6 dB to full level. It turns down at once and comes back
/// slowly. What is no number becomes silence.
struct CueLimiter {
    /// A touch below -6 dB.
    static let ceiling: Float = 0.501
    private static let comesBackIn = 0.08

    private var factor: Float = 1
    private let back: Float

    init(rate: Double) { back = Float(1 - exp(-1 / (Self.comesBackIn * rate))) }

    mutating func limit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0 }
        factor += (1 - factor) * back
        let level = abs(sample)
        if level * factor > Self.ceiling { factor = Self.ceiling / level }
        // The second limit only catches what is lost by rounding.
        return min(max(sample * factor, -Self.ceiling), Self.ceiling)
    }
}

/// Plays one channel into the first two outputs of a card, as long as somebody wants to hear it. One per
/// opened card.
///
/// Everything here runs on the real-time thread of that card. It takes no lock, waits for nothing and
/// allocates no memory.
final class CueVoice: OutputBlocks {
    private struct State {
        /// Which one it plays, and how far it is open.
        var current = CueWishes.nothing
        var fade = Fade()
        /// The bridge through which it comes. `nil`: nobody has this channel yet, or that bridge does not
        /// run. Before that nobody knows how long the way is.
        var place: Int?
        /// So many frames of the one before may still come out of the bridge.
        var waits = 0
        var volume: Float = 0
        var limiter: CueLimiter
    }

    /// In and out.
    static let fadeTime = 0.02
    /// Louder it only gets by 40 dB per second. Whoever moves the slider too far has time to let go.
    private static let louderPerSecond = 40.0
    /// Until the thread of the network has noticed that it should copy another channel.
    private static let changeTime = 10 * FrameTime.millisecond

    private let wishes: CueWishes
    private let feeds: [CueFeed]
    /// One for every feed.
    private let bridges: [ClockBridge]
    private let fadeFrames: Int
    private let rate: Double
    private let louder: Float
    private let isEnding = Atomic(false)
    private let quietBlocks = Atomic(0)
    /// Counts on with every block. If it does not, the card is stuck.
    let blocks = Atomic(0)
    // Data races: all of these belong to the thread of the card.
    private nonisolated(unsafe) let state: UnsafeMutablePointer<State>
    private nonisolated(unsafe) let room: UnsafeMutablePointer<Float>

    /// `nil`: a card with this rate cannot be used.
    init?(rate: Double, _ wishes: CueWishes, _ feeds: [CueFeed]) {
        let bridges = feeds.compactMap { _ in
            ClockBridge(from: Double(FrameTime.rate), channels: 1, to: rate)
        }
        guard bridges.count == feeds.count, bridges.count == CueWishes.feeds else { return nil }
        for bridge in bridges { bridge.patch.connect(0, to: 0) }
        (self.wishes, self.feeds, self.bridges, self.rate) = (wishes, feeds, bridges, rate)
        fadeFrames = Int((Self.fadeTime * rate).rounded(.up))
        louder = Float(pow(10, Self.louderPerSecond / 20 / rate))
        state = .allocate(capacity: 1)
        state.initialize(to: State(limiter: CueLimiter(rate: rate)))
        room = .allocate(capacity: ClockBridge.frameLimit)
        room.initialize(repeating: 0, count: ClockBridge.frameLimit)
        // What still lies there from the last time is too old.
        for feed in feeds { feed.readAll { _, _ in } }
    }

    deinit {
        state.deallocate()
        room.deallocate()
    }

    /// From now on it fades out and stays silent, whatever anybody wants.
    func end() { isEnding.store(true, ordering: .relaxed) }

    /// After `end`: it is silent, and what the card had already taken before has been heard too.
    var isOver: Bool { quietBlocks.load(ordering: .relaxed) >= 3 }

    func play(_ output: UnsafeMutableAudioBufferListPointer, at stamp: AudioTimeStamp) {
        let time = stamp.mFlags.contains(.hostTimeValid) ? HostClock.time(ofTicks: stamp.mHostTime) : 0
        play(output, at: time, now: HostClock.now)
    }

    func play(_ output: UnsafeMutableAudioBufferListPointer, at time: Int64, now: Int64) {
        blocks.add(1, ordering: .relaxed)
        let (left, right, frames) = Self.outputs(output)
        for i in bridges.indices { fill(bridges[i], from: feeds[i], now) }
        guard let left, frames > 0, frames <= ClockBridge.frameLimit else { return }
        for bridge in bridges where bridge.beginReading() {
            bridge.find(frames: frames, at: time, now: now)
            bridge.endReading()
        }
        let s = state
        let isEnding = isEnding.load(ordering: .relaxed)
        let wish = isEnding ? CueWishes.nothing : wishes.wishNow()
        if s.pointee.fade.isClosed, wish != s.pointee.current {
            // Nothing is heard now. So the threads of the network may copy the other one.
            (s.pointee.current, s.pointee.place) = (wish, nil)
            wishes.tap(wish)
            s.pointee.volume = wishes.volume.load(ordering: .relaxed)
        }
        // A stream may move to another timeline. Then it fades out here, and in again there.
        let place = wishes.feed(of: s.pointee.current)
        if s.pointee.fade.isClosed, s.pointee.place != place {
            s.pointee.place = nil
            if let place, let delay = bridges[place].status(at: now).delay {
                s.pointee.place = place
                s.pointee.waits = Int(Double(delay + Self.changeTime) / 1e9 * rate)
            }
        }
        guard let bridge = s.pointee.place.map({ bridges[$0] }), bridge.beginReading() else {
            wishes.heard.store(CueWishes.nothing, ordering: .relaxed)
            s.pointee.fade = Fade()
            if isEnding { quietBlocks.add(1, ordering: .relaxed) }
            return
        }
        bridge.read(0, into: room, stride: 1)
        bridge.endReading()
        let isOpen = wish == s.pointee.current && place == s.pointee.place && s.pointee.waits <= 0
        s.pointee.waits = max(0, s.pointee.waits - frames)
        wishes.heard.store(isOpen ? s.pointee.current : CueWishes.nothing, ordering: .relaxed)
        let volume = wishes.volume.load(ordering: .relaxed)
        for frame in 0..<frames {
            if volume < s.pointee.volume {
                s.pointee.volume += (volume - s.pointee.volume) * 4 / Float(fadeFrames)
            } else {
                s.pointee.volume = min(volume, max(s.pointee.volume, 0.0005) * louder)
            }
            let level = s.pointee.fade.move(up: isOpen, of: fadeFrames) * s.pointee.volume
            let sample = s.pointee.limiter.limit(room[frame] * level)
            left.samples[frame * left.stride] = sample
            if let right { right.samples[frame * right.stride] = sample }
        }
    }

    private func fill(_ bridge: ClockBridge, from feed: CueFeed, _ now: Int64) {
        feed.readAll { time, samples in
            guard bridge.ring.begin(frames: CueFeed.frames, time: time, now: now) else { return }
            // Without any sound, the ring itself fades out what was there before.
            if let samples { bridge.ring.write(0, from: samples, stride: 1) }
            bridge.ring.end()
        }
    }

    private typealias Channel = (samples: UnsafeMutablePointer<Float>, stride: Int)

    /// The first two channels, wherever they are. Some cards give all of them in one buffer, others each in
    /// its own.
    private static func outputs(
        _ buffers: UnsafeMutableAudioBufferListPointer
    ) -> (left: Channel?, right: Channel?, frames: Int) {
        var (left, right, frames) = (nil as Channel?, nil as Channel?, 0)
        for i in 0..<buffers.count {
            let count = Int(buffers[i].mNumberChannels)
            guard count > 0, let data = buffers[i].mData?.assumingMemoryBound(to: Float.self)
            else { continue }
            let length = Int(buffers[i].mDataByteSize) / (count * MemoryLayout<Float>.size)
            if left == nil {
                (left, frames) = ((data, count), length)
                if count > 1 { right = (data + 1, count) }
            } else if right == nil, length >= frames {
                right = (data, count)
            }
            if right != nil { break }
        }
        return (left, right, frames)
    }
}
