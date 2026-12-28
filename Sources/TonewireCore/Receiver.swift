// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Puts up to eight streams together: takes their packets as they come, and gives blocks of 48 frames in
/// which everything belongs to the same moment.
///
/// **One timeline.** All streams lie on it by their timestamps. The same timestamp means the same moment, no
/// matter when a packet arrives and where it begins. If the timestamps of a stream do not fit its arrival,
/// compared with the others (more than 10 ms off), it gets a fixed offset of its own.
///
/// **When a block goes out.** As soon as all streams are there that are running. If one is missing, the block
/// waits until 2 ms after the moment at which its packet would have been punctual. If even the first packet
/// for this block came late, it waits longer by that much. So a stream that is always 1.5 ms behind, or has
/// longer packets, does not count as late. Nobody waits for one that has been quiet for 20 ms. If all are
/// quiet, nothing goes out at all, and whoever takes the blocks must fade out.
///
/// **If something is missing,** the sound before it goes on backwards and fades out within 1 ms. When
/// something comes again, it fades in within 5 ms. The other streams do not notice.
///
/// **Time.** Nobody says when a frame was recorded. The arrival varies, but no packet ever comes too early. So
/// the most punctual ones of the last two seconds count. The timeline follows them, at most 300 millionths
/// faster or slower.
///
/// Everything runs on the same thread, without waiting and without allocating memory.
public final class Receiver {
    public struct Block: Equatable, Sendable {
        /// When its first frame was recorded.
        public let time: Int64
        /// One bit for every slot that has sound in it. All others are silent.
        public let audible: UInt8
    }

    public static let slots = 8
    /// No stream has more.
    public static let channelLimit = ReceivedStream.channelLimit
    /// Per block.
    public static let blockFrames = ReceivedStream.blockFrames

    /// A block waits this long for what is missing.
    private static let patience = 2 * FrameTime.millisecond
    /// After this long another talker may take the place of one that is gone.
    private static let replacedAfter = 100 * FrameTime.millisecond
    /// How far a timestamp may be from what its arrival lets us expect.
    private static let tolerance = 100 * FrameTime.millisecond
    private static let ownTimeFrom = 10 * FrameTime.millisecond
    /// This close to its old time it is punctual again.
    private static let punctualAgain = 5 * FrameTime.millisecond
    /// If everything from it comes too late, we take it for a jam for this long. After that we believe
    /// that it stays this way.
    private static let jamLimit = 5 * FrameTime.second
    /// If one drifts this far away, it has another clock than the others.
    private static let driftLimit = 15 * FrameTime.millisecond
    private static let speedLimit = 300e-6

    private let streams: UnsafeMutablePointer<ReceivedStream>
    /// The last block, slot by slot and channel by channel.
    private let sound: UnsafeMutablePointer<Float>

    // MARK: The timeline

    /// When frame 0 was recorded. `nil`: no stream has played yet.
    private var origin: Int64?
    private var adjusted: Int64 = 0
    /// Fractions of a nanosecond by which the origin still has to move.
    private var remainder = 0.0
    /// The next frame that goes out. Without an offset the timestamp is the number of the frame,
    /// modulo 2³².
    private var position: Int64 = 0
    /// Up to here something is already there, no matter from whom.
    private var furthest: Int64 = 0
    /// For every block up to there: how much later than the most punctual ones the first packet came
    /// that reached it.
    private let lateness: UnsafeMutablePointer<Int64>
    /// More blocks than a stream can be ahead.
    private static let latenessCount: Int64 = 512

    public init() {
        lateness = .allocate(capacity: Int(Self.latenessCount))
        lateness.initialize(repeating: 0, count: Int(Self.latenessCount))
        streams = .allocate(capacity: Self.slots)
        for slot in 0..<Self.slots { (streams + slot).initialize(to: ReceivedStream()) }
        let size = Self.slots * Self.channelLimit * Self.blockFrames
        sound = .allocate(capacity: size)
        sound.initialize(repeating: 0, count: size)
    }

    deinit {
        for slot in 0..<Self.slots { streams[slot].free() }
        streams.deinitialize(count: Self.slots)
        streams.deallocate()
        sound.deallocate()
        lateness.deallocate()
    }

    /// From now on this stream belongs in this slot. `nil`: none. What still plays there fades out.
    /// If there is no such slot, nothing happens.
    public func expect(_ expected: ExpectedStream?, in slot: Int) {
        stream(slot)?.pointee.startOver(expecting: expected)
    }

    /// `nil`: there is no such slot. Behind the last one lies memory that belongs to others.
    private func stream(_ slot: Int) -> UnsafeMutablePointer<ReceivedStream>? {
        (0..<Self.slots).contains(slot) ? streams + slot : nil
    }

    // MARK: - A packet

    /// `source` is the address it came from, and `arrival` the time at which the system received it.
    ///
    /// Check before that it was sent to the address of this stream. Many streams share a port
    /// (SPEC section 2).
    public func take(_ raw: UnsafeRawBufferPointer, from source: UInt32, in slot: Int, arrival: Int64) {
        guard let s = stream(slot), let expected = s.pointee.expected else { return }
        s.pointee.lastAnything = max(arrival, s.pointee.lastAnything ?? .min)
        guard let packet = RTPPacket(raw) else {
            s.pointee.unusable += 1
            return
        }
        s.pointee.unusable = 0
        if !s.pointee.isAccepted { s.pointee.measure(packet) }
        guard expected.allows(packet.payloadType, from: source) else {
            // Somebody else may still be the right one. But if there is only this one, say so.
            if !s.pointee.isAccepted, s.pointee.probe == nil {
                s.pointee.refusal = .otherPayloadType(packet.payloadType)
            }
            return
        }
        if s.pointee.isAccepted {
            if s.pointee.continues(packet, arrival, tolerance: Self.tolerance) {
                guard s.pointee.keepsJumping else { return play(s, packet, raw, arrival) }
                // Eight channels with 12 frames are as long as two with 48: check it from the start.
                s.pointee.startOver()
            } else {
                // Another talker, or it has started again. As long as the old one still sends, it stays.
                guard arrival - s.pointee.lastArrival > Self.replacedAfter else { return }
                s.pointee.isAccepted = false
                s.pointee.missingSince = s.pointee.lastArrival
            }
        }
        var isJam = false
        if let origin, let since = s.pointee.missingSince, let frames = s.pointee.framesAsBefore(packet) {
            let frame = place(packet.timestamp, s.pointee.offset)
            let here = arrival - FrameTime.duration(ofFrames: frame + Int64(frames))
            if abs(here - origin) <= Self.punctualAgain {
                // It was only stuck in a jam and is as punctual as before: it goes on at once.
                s.pointee.begin(
                    at: frame, packet, frames: frames, punctual: here, position: position, format: nil, arrival)
                s.pointee.probe = nil
                return play(s, packet, raw, arrival)
            }
            isJam = (0..<2 * FrameTime.second).contains(here - origin) && arrival - since < Self.jamLimit
        }
        check(s, packet, raw, arrival, isJam: isJam)
    }

    /// Nobody knows yet what this talker sends.
    ///
    /// `isJam`: it will probably be punctual again soon. Until then we do not put it anywhere.
    private func check(
        _ s: UnsafeMutablePointer<ReceivedStream>, _ packet: RTPPacket, _ raw: UnsafeRawBufferPointer,
        _ arrival: Int64, isJam: Bool
    ) {
        guard let expected = s.pointee.expected else { return }
        func new() -> StreamProbe { StreamProbe(packet, arrival, expected: expected.format) }
        guard let probe = s.pointee.probe else {
            s.pointee.probe = new()
            // That was about somebody else.
            if case .otherPayloadType = s.pointee.refusal { s.pointee.refusal = nil }
            return
        }
        guard probe.ssrc == packet.ssrc, probe.payloadType == packet.payloadType else {
            if arrival - probe.lastArrival > Self.replacedAfter { s.pointee.probe = new() }
            return
        }
        switch s.pointee.probe!.take(packet, raw, arrival) {
        case .undecided:
            return
        case .unreadable:
            s.pointee.refusal = .unreadable
        case .known(_, let rate) where rate != FrameTime.rate:
            s.pointee.refusal = .otherRate(rate)
        case .known(let channels, _) where channels != expected.channels:
            s.pointee.refusal = .otherChannels(channels)
        case .known where isJam:
            return
        case .known:
            begin(s, s.pointee.probe!, packet, arrival)
            s.pointee.probe = nil
            return play(s, packet, raw, arrival)
        }
        // Maybe it still changes: go on checking.
        s.pointee.probe = new()
    }

    /// Puts a stream that we know now on the timeline.
    private func begin(
        _ s: UnsafeMutablePointer<ReceivedStream>, _ probe: StreamProbe, _ packet: RTPPacket, _ arrival: Int64
    ) {
        func isOtherAccepted(_ slot: Int) -> Bool { streams + slot != s && streams[slot].isAccepted }
        let isAlone = !(0..<Self.slots).contains {
            isOtherAccepted($0) && arrival - streams[$0].lastArrival < FrameTime.second
        }
        s.pointee.offset = 0
        if let origin, !isAlone {
            /// So much later than expected its most punctual packets would come with this offset.
            func off(_ offset: UInt32) -> Int64 {
                let first = place(packet.timestamp, offset) - probe.distance
                return probe.start - FrameTime.duration(ofFrames: first) - origin
            }
            if abs(off(0)) > Self.ownTimeFrom {
                // Maybe it fits another one that already has its own time too.
                var shared: UInt32?
                for slot in 0..<Self.slots where isOtherAccepted(slot) {
                    if abs(off(streams[slot].offset)) <= Self.ownTimeFrom { shared = streams[slot].offset }
                }
                s.pointee.offset = shared ?? ownOffset(packet.timestamp, off: off(0))
            }
        } else {
            // It is alone: the timeline begins anew with it. The others must find their place after that.
            for slot in 0..<Self.slots where isOtherAccepted(slot) { streams[slot].startOver() }
            // Far above zero, so that the frame before it has a valid number too.
            let frame = 1 << 33 | Int64(packet.timestamp)
            origin = probe.start - FrameTime.duration(ofFrames: frame - probe.distance)
            adjusted = arrival
            jump(to: frame)
        }
        let frame = place(packet.timestamp, s.pointee.offset)
        s.pointee.begin(
            at: frame, packet, frames: probe.frames,
            punctual: probe.start - FrameTime.duration(ofFrames: frame - probe.distance), position: position,
            format: probe.format, arrival)
    }

    /// Its packets should begin where a block begins. Otherwise every block would wait for the next one.
    private func ownOffset(_ timestamp: UInt32, off: Int64) -> UInt32 {
        let length = Int64(Self.blockFrames)
        let frames = FrameTime.frames(in: off)
        let beyond = (place(timestamp, 0) + frames - position) % length
        let rest = beyond < 0 ? beyond + length : beyond
        return UInt32(truncatingIfNeeded: frames - (rest > length / 2 ? rest - length : rest))
    }

    /// The frame on the timeline that belongs to this timestamp: the closest one to the position.
    private func place(_ timestamp: UInt32, _ offset: UInt32) -> Int64 {
        let distance = timestamp &+ offset &- UInt32(truncatingIfNeeded: position)
        return position + Int64(Int32(bitPattern: distance))
    }

    private func isAnyRunning(at now: Int64) -> Bool {
        (0..<Self.slots).contains { streams[$0].isRunning(at: now) }
    }

    private func play(
        _ s: UnsafeMutablePointer<ReceivedStream>, _ packet: RTPPacket, _ raw: UnsafeRawBufferPointer,
        _ arrival: Int64
    ) {
        guard s.pointee.isInFormat(packet, raw) else {
            // Before any of it is heard, or with very short packets after one millisecond at most. What
            // came before fades out, and it is checked again from the start.
            s.pointee.startOver()
            s.pointee.refusal = .unreadable
            return
        }
        let frame = place(packet.timestamp, s.pointee.offset)
        // If all were quiet until just now, nobody makes up for the pause. A short one is filled by the
        // stream itself.
        if !isAnyRunning(at: arrival), frame - position >= Int64(2 * Self.blockFrames) { jump(to: frame) }
        s.pointee.take(packet, raw, at: frame, position: position, arrival)
        remember(s.pointee.lateness, until: s.pointee.end)
        adjust(at: arrival)
        if let origin, let punctual = s.pointee.punctual.value, abs(punctual - origin) > Self.driftLimit {
            s.pointee.startOver()
            // When this shows, everything has already been too late for two seconds.
            if punctual > origin { s.pointee.missingSince = arrival - 2 * FrameTime.second }
        }
    }

    private func remember(_ late: Int64, until end: Int64) {
        guard end > furthest else { return }
        let length = Int64(Self.blockFrames)
        // From the first block that nobody has reached yet to the one that is full now.
        let from = max(0, (furthest - position) / length)
        let to = min((end - position) / length, from + Self.latenessCount)
        for block in from..<max(from, to) { lateness[latenessPlace(position / length + block)] = late }
        furthest = end
    }

    private func latenessPlace(_ block: Int64) -> Int { Int(block & (Self.latenessCount - 1)) }

    private func jump(to frame: Int64) {
        position = frame
        furthest = frame
        for slot in 0..<Self.slots { streams[slot].goSilent(at: frame) }
    }

    /// Moves the timeline after the most punctual packets.
    private func adjust(at time: Int64) {
        // Whoever has its own time only has a say if nobody else is there.
        var target = Int64.max
        var ownTarget = Int64.max
        for slot in 0..<Self.slots where streams[slot].isRunning(at: time) {
            guard let punctual = streams[slot].punctual.value else { continue }
            if streams[slot].offset == 0 {
                target = min(target, punctual)
            } else {
                ownTarget = min(ownTarget, punctual)
            }
        }
        if target == .max { target = ownTarget }
        guard target != .max, let origin, time > adjusted else { return }
        let elapsed = Double(time - adjusted)
        let limit = elapsed * Self.speedLimit
        adjusted = time
        // Made up for in half a second.
        let step = min(max(Double(target - origin) * min(1, elapsed / 0.5e9), -limit), limit) + remainder
        self.origin = origin + Int64(step.rounded(.down))
        remainder = step - step.rounded(.down)
    }

    // MARK: - A block

    /// The next block, if it may already go out. Ask again right after that.
    ///
    /// Everything that arrived until `now` must have been taken before.
    public func nextBlock(at now: Int64) -> Block? {
        guard let origin, let deadline = deadline(at: now), deadline <= now else { return nil }
        var audible: UInt8 = 0
        for slot in 0..<Self.slots {
            let target = sound + slot * Self.channelLimit * Self.blockFrames
            if streams[slot].writeBlock(from: position, to: target) { audible |= 1 << UInt8(slot) }
        }
        let time = origin + FrameTime.duration(ofFrames: position)
        position += Int64(Self.blockFrames)
        return Block(time: time, audible: audible)
    }

    /// 48 frames of one channel from the last block. Only if something is audible in this slot, and
    /// only until the next block.
    public func sound(in slot: Int, channel: Int) -> UnsafePointer<Float> {
        precondition((0..<Self.slots).contains(slot) && (0..<Self.channelLimit).contains(channel))
        return UnsafePointer(sound + (slot * Self.channelLimit + channel) * Self.blockFrames)
    }

    /// How many channels lie in this slot of the last block.
    public func channels(in slot: Int) -> Int { stream(slot)?.pointee.channels ?? 0 }

    /// When the next block goes out at the latest. `.min`: at once. `nil`: not before something
    /// comes again.
    public func deadline(at now: Int64) -> Int64? {
        guard isAnyRunning(at: now) else { return nil }
        let end = position + Int64(Self.blockFrames)
        var isComplete = true
        var last = Int64.min
        for slot in 0..<Self.slots where streams[slot].isRunning(at: now) {
            guard !streams[slot].has(position, count: Self.blockFrames) else { continue }
            isComplete = false
            last = max(last, streams[slot].expectedArrival(of: end))
        }
        if isComplete { return .min }
        guard furthest >= end else { return nil }
        return last + lateness[latenessPlace(position / Int64(Self.blockFrames))] + Self.patience
    }

    // MARK: - Reading it off

    // If there is no such slot, there is nothing in it.

    public func status(of slot: Int, at now: Int64) -> StreamStatus {
        stream(slot)?.pointee.status(at: now) ?? StreamStatus()
    }

    /// Who plays in this slot. `nil`: nobody, or it is still being checked.
    public func talker(in slot: Int) -> (ssrc: UInt32, payloadType: UInt8)? { stream(slot)?.pointee.talker }

    /// Are the timestamps of these two from the same clock?
    public func fitTogether(_ a: Int, _ b: Int) -> Bool {
        guard let a = stream(a), let b = stream(b) else { return false }
        return a.pointee.offset == b.pointee.offset
    }

    /// How often it was away for a second or longer and came back, and for how many nanoseconds the
    /// last time.
    public func outages(in slot: Int) -> (count: Int, last: Int64) {
        stream(slot).map { ($0.pointee.outages, $0.pointee.lastOutage) } ?? (0, 0)
    }

    /// The highest level since the last time someone asked.
    public func takePeak(in slot: Int) -> Float { stream(slot)?.pointee.takePeak() ?? 0 }
}
