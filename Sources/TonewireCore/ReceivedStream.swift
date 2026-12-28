// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// One stream from the network: orders its packets, counts what is missing and keeps the sound until
/// it is its turn. Where something is missing it fades out, and fades in again after that.
///
/// It belongs to a `Receiver` that puts it on a timeline. All positions here are frames on that timeline.
/// Everything runs on the thread that also takes the packets: no locks, no waiting, and memory only
/// when it is created.
///
/// Whoever creates one must call `free` in the end, and must never use a copy.
struct ReceivedStream {
    /// No stream has more: eight channels of L24 still fit into one packet (SPEC section 2).
    static let channelLimit = 8
    /// How many frames go out at once.
    static let blockFrames = 48
    /// After that nobody waits for it any longer.
    static let quietAfter = 20 * FrameTime.millisecond

    /// 0.34 seconds.
    private static let capacity = 1 << 14
    private static let mask = Int64(capacity - 1)
    private static let smallJump = 15 * FrameTime.millisecond
    /// Just below 1 ms: so it is exactly silent after a single missing packet.
    private static let fadeOutStep: Float = 1 / 47.9
    private static let fadeInStep: Float = 1 / 240

    /// What should arrive here. `nil`: nothing.
    private(set) var expected: ExpectedStream?
    /// This many can be heard at the moment.
    private(set) var channels = 0

    // MARK: The talker

    /// Which timeline of the receiver it lies on.
    private(set) var timeline = 0
    /// So often it had to start over because it drifted away from the others there.
    var drifts = 0
    /// So far it was away from the zero of its timeline after the last packet, in nanoseconds.
    var distance: Int64 = 0

    /// We know what it sends, and it fits.
    var isAccepted = false
    /// As long as it is not accepted: what we have found out so far.
    var probe: StreamProbe?
    /// Since then it is no longer punctual. It is checked again, but only for that reason.
    /// If it comes back as punctual as before, there is no need to.
    var missingSince: Int64?
    /// The last packet as long as it is not accepted, and what the one before said about its frames.
    private var measured: (ssrc: UInt32, sequenceNumber: UInt16, timestamp: UInt32)?
    private var bytesPerFrame: Int?
    /// It has been heard before.
    private var hasPlayed = false
    /// Why it is not heard.
    var refusal: StreamState?
    /// Its timestamps differ from those of the others by this much.
    var offset: UInt32 = 0
    private var ssrc: UInt32 = 0
    private var payloadType: UInt8 = 0
    /// Per packet.
    private var frames = 0
    private var bytesPerSample = 3
    private var log = SequenceLog()
    /// In so many packets in a row the sequence number and the timestamp moved by different amounts.
    private var jumps = 0
    /// The timestamp that would follow the furthest packet, and the frame that belongs to it.
    private var nextTimestamp: UInt32 = 0
    private(set) var end: Int64 = 0
    /// Of the last packet that was accepted.
    private var lastTimestamp: UInt32 = 0
    private var lastSequenceNumber: UInt16 = 0

    // MARK: Arrival

    /// When a packet last came from it.
    private(set) var lastArrival = ReceivedStream.never
    private static let never = Int64.min / 2
    /// The same, even if nobody could read it.
    var lastAnything: Int64?
    /// This many in a row that nobody could read.
    var unusable = 0
    /// The zero of the timeline, reckoned after each packet: smallest for the most punctual ones.
    private(set) var punctual = SlidingMinimum()
    /// The furthest packet came this much later than the most punctual ones.
    private(set) var lateness: Int64 = 0
    private var lastSound: Int64 = 0
    /// In packets of its length: what never came.
    private var lost = 0
    private var late = 0
    private var hasBeenInTime = false
    private var peak: Float = 0
    /// How often it was away for a second or longer and came back, and for how long the last time.
    private(set) var outages = 0
    private(set) var lastOutage: Int64 = 0

    // MARK: The format

    private var format = FormatCheck(.l24)
    /// 1: fully open. Below that it was not clear until just now whether it is the right format.
    private var opening: Float = 1
    /// The same for the first of every three channels, if it could be heard before the others.
    private var firstOpening: Float = 1

    // MARK: The ring

    /// One ring per channel, one after the other.
    private let samples: UnsafeMutablePointer<Float>
    /// Which frame lies at each place. What went out is stored the way it sounded.
    private let frameNumbers: UnsafeMutablePointer<Int64>

    // MARK: The fade

    /// 1: fully open.
    private var fade: Float = 0
    /// Above 0: it fades out, with what sounded before `mirrorStart`, played backwards.
    private var mirrored: Int64 = 0
    private var mirrorStart: Int64 = 0
    /// Nothing that belongs to it lies further back.
    private var playsFrom: Int64 = 0

    init() {
        samples = .allocate(capacity: Self.channelLimit * Self.capacity)
        samples.initialize(repeating: 0, count: Self.channelLimit * Self.capacity)
        frameNumbers = .allocate(capacity: Self.capacity)
        frameNumbers.initialize(repeating: -1, count: Self.capacity)
    }

    func free() {
        samples.deallocate()
        frameNumbers.deallocate()
    }

    // MARK: - Who sends

    /// Forgets who sends. What is already here still plays to its end.
    mutating func startOver(expecting new: ExpectedStream?) {
        if new != expected {
            (lastAnything, hasPlayed, unusable, lost, late, peak) = (nil, false, 0, 0, 0, 0)
            drifts = 0
            (lastArrival, outages, lastOutage) = (Self.never, 0, 0)
            log = SequenceLog()
        }
        expected = new
        isAccepted = false
        missingSince = nil
        probe = nil
        refusal = nil
        (measured, bytesPerFrame) = (nil, nil)
    }

    /// The same once more, because something about it is wrong now.
    mutating func startOver() { startOver(expecting: expected) }

    /// How large the frames are follows from two packets in a row. Only for whoever wants to know what that is.
    mutating func measure(_ packet: RTPPacket) {
        defer { measured = (packet.ssrc, packet.sequenceNumber, packet.timestamp) }
        guard let measured, measured.ssrc == packet.ssrc,
              packet.sequenceNumber == measured.sequenceNumber &+ 1
        else { return }
        let frames = Int(packet.timestamp &- measured.timestamp)
        let isRegular = frames > 0 && packet.audio.count.isMultiple(of: frames)
        bytesPerFrame = isRegular ? packet.audio.count / frames : nil
    }

    /// How many frames this packet has, if the missing talker still sends the same as before.
    func framesAsBefore(_ packet: RTPPacket) -> Int? {
        guard missingSince != nil, channels == expected?.channels, isSame(packet) else { return nil }
        return frames
    }

    /// Same talker, same payload type, same length.
    private func isSame(_ packet: RTPPacket) -> Bool {
        packet.ssrc == ssrc && packet.payloadType == payloadType
            && packet.audio.count == bytesPerSample * channels * frames
    }

    /// It is heard from this packet on.
    ///
    /// `punctual` is the zero of the timeline as this stream sees it, and `position` the next frame
    /// that goes out. `format`: what the check knows about it; `nil`: what we knew still holds.
    mutating func begin(
        at frame: Int64, _ packet: RTPPacket, frames: Int, punctual: Int64, position: Int64,
        format: FormatCheck?, _ arrival: Int64
    ) {
        (ssrc, payloadType, self.frames) = (packet.ssrc, packet.payloadType, frames)
        (nextTimestamp, end) = (packet.timestamp, frame)
        lastTimestamp = packet.timestamp &- UInt32(frames)
        lastSequenceNumber = packet.sequenceNumber &- 1
        log.start(at: packet.sequenceNumber &- 1)
        jumps = 0
        if let format { self.format = format }
        bytesPerSample = self.format.bytesPerSample
        opening = self.format.isCleared ? 1 : 0
        firstOpening = self.format.isFirstCleared ? 1 : 0
        self.punctual = SlidingMinimum()
        self.punctual.take(punctual, at: arrival)
        frameNumbers.update(repeating: -1, count: Self.capacity)
        channels = expected?.channels ?? 0
        lastSound = arrival
        refusal = nil
        isAccepted = true
        missingSince = nil
        hasPlayed = true
        (measured, bytesPerFrame, hasBeenInTime) = (nil, nil, false)
        distance = 0
        goSilent(at: position)
    }

    /// Does this packet come from the same talker, and does it go on where that one was?
    /// `tolerance`: how far its timestamp may be from what its arrival lets us expect.
    mutating func continues(_ packet: RTPPacket, _ arrival: Int64, tolerance: Int64) -> Bool {
        guard isSame(packet) else { return false }
        let ahead = Int64(Int32(bitPattern: packet.timestamp &- nextTimestamp))
        let pause = arrival - lastArrival
        // A single one that skips a second or more is wrong, even if its sequence number and its
        // timestamp fit together. If we believed it, all real ones after it would be overtaken.
        if ahead == Int64((log.distance(to: packet.sequenceNumber) - 1) * frames), pause < FrameTime.second,
           FrameTime.duration(ofFrames: ahead) < FrameTime.second {
            jumps = 0
            (lastTimestamp, lastSequenceNumber) = (packet.timestamp, packet.sequenceNumber)
            return true
        }
        // The sequence number says something else, or it was away for long. What counts is whether the
        // timestamp fits the arrival.
        guard abs(FrameTime.duration(ofFrames: ahead) - pause) <= tolerance else { return false }
        // What was missing in the pause was not lost one by one.
        log.start(at: packet.sequenceNumber &- 1)
        // A single jump, and after that it goes on at the same pace. Backwards it takes a while until it
        // is past the furthest packet again, and it never usefully makes up for more than 15 ms that way.
        let step = Int32(bitPattern: packet.timestamp &- lastTimestamp)
        let packets = Int32(Int16(bitPattern: packet.sequenceNumber &- lastSequenceNumber))
        let isSteady = step == packets * Int32(frames)
            && FrameTime.duration(ofFrames: ahead) > -Self.smallJump
        jumps = isSteady ? 0 : jumps + 1
        (lastTimestamp, lastSequenceNumber) = (packet.timestamp, packet.sequenceNumber)
        return true
    }

    /// One jump is one jump, and forwards with an overtaken packet it is three. If it does not stop,
    /// its packets are as long as before but have other frames and channels.
    var keepsJumping: Bool { jumps > 3 }

    /// Ask before `take`. `false`: it is another format and would be loud noise.
    mutating func isInFormat(_ packet: RTPPacket, _ raw: UnsafeRawBufferPointer) -> Bool {
        format.take(raw, packet.audio, frames: frames, channels: channels)
    }

    // MARK: - Sound

    /// `frame` is where the packet belongs, and `position` the next frame that goes out.
    mutating func take(
        _ packet: RTPPacket, _ raw: UnsafeRawBufferPointer, at frame: Int64, position: Int64, _ arrival: Int64
    ) {
        let wasAway = lastArrival != Self.never && arrival - lastArrival >= FrameTime.second
        if wasAway {
            outages += 1
            lastOutage = arrival - lastArrival
        }
        // The others have gone on without it.
        if arrival - lastArrival >= Self.quietAfter { hasBeenInTime = false }
        lastArrival = max(lastArrival, arrival)
        switch log.take(packet.sequenceNumber) {
        case .stale: return
        case .late: lost = max(0, lost - 1)
        case .new:
            // By the timestamp and not by the number: a talker that has left out sound counts its packets on as if
            // nothing had happened. And if only the number jumps, nothing is missing. After a real pause nothing was
            // lost one by one, see `outages`.
            if !wasAway, frame > end { lost += Int((frame - end + Int64(frames) - 1) / Int64(frames)) }
        }
        let here = arrival - FrameTime.duration(ofFrames: frame + Int64(frames))
        punctual.take(here, at: arrival)
        if frame + Int64(frames) > end {
            end = frame + Int64(frames)
            nextTimestamp = packet.timestamp &+ UInt32(frames)
            lateness = max(0, here - (punctual.value ?? here))
        }
        // It did not play at all before `playsFrom`. And whoever comes to others that already play, or comes back to
        // them, first has to find his place.
        if frame >= position { hasBeenInTime = true } else if hasBeenInTime, frame >= playsFrom { late += 1 }
        // After a jump its packets may have other frames and channels than before. L24 with four channels
        // and 16 frames is as long as L16 with two and 48. So L16 waits for the next packet.
        guard !format.isL16 || jumps == 0 else { return }
        // What is too late does not go out any more, and there is no room for what is too far ahead.
        let from = Int(min(max(0, position - frame), Int64(frames)))
        let to = Int(min(Int64(frames), max(0, position + Int64(Self.capacity) - 256 - frame)))
        guard from < to else { return }

        let (isCleared, isFirstCleared) = (format.isCleared, format.isFirstCleared)
        var highest: UInt32 = 0
        var highestHeard: UInt32 = 0
        for i in from..<to {
            let factor = isCleared ? Self.open(&opening) : 0
            let firstFactor = isFirstCleared ? Self.open(&firstOpening) : factor
            let place = Int((frame + Int64(i)) & Self.mask)
            frameNumbers[place] = frame + Int64(i)
            for channel in 0..<channels {
                let b = packet.audio.lowerBound + bytesPerSample * (i * channels + channel)
                // At the very top of the word the sign comes along by itself.
                var word = UInt32(raw[b]) << 24 | UInt32(raw[b + 1]) << 16
                if bytesPerSample == 3 { word |= UInt32(raw[b + 2]) << 8 }
                let value = Int32(bitPattern: word) >> 8
                highest = max(highest, value.magnitude)
                let isFirst = isFirstCleared && channel % 3 == 0
                if isCleared || isFirst { highestHeard = max(highestHeard, value.magnitude) }
                let heard = isFirst ? firstFactor : factor
                samples[channel * Self.capacity + place] = Float(value) / 8_388_608 * heard
            }
        }
        if highest > 0 { lastSound = arrival }
        peak = max(peak, Float(highestHeard) / 8_388_608)
    }

    /// Did anything come in the last 20 ms, or for as long as the others wait?
    func isRunning(at now: Int64, patience: Int64 = 0) -> Bool {
        isAccepted && now - lastArrival < max(Self.quietAfter, patience)
    }

    func has(_ start: Int64, count: Int) -> Bool {
        for i in start..<start + Int64(count) where frameNumbers[Int(i & Self.mask)] != i { return false }
        return true
    }

    /// When the packet with the frame before `limit` would be here if it is punctual.
    func expectedArrival(of limit: Int64) -> Int64 {
        // The borders of its packets always lie in the same grid.
        let missing = limit - end
        let length = Int64(frames)
        let border = end + (missing > 0 ? (missing + length - 1) / length : missing / length) * length
        return (punctual.value ?? 0) + FrameTime.duration(ofFrames: border)
    }

    /// Its frames have other numbers from now on. So nothing that lies here may be taken for one of them.
    mutating func move(to timeline: Int, at frame: Int64) {
        self.timeline = timeline
        frameNumbers.update(repeating: -1, count: Self.capacity)
        goSilent(at: frame)
    }

    /// It goes on at another position, and before that was silence.
    mutating func goSilent(at frame: Int64) {
        fade = 0
        mirrored = 0
        playsFrom = frame
    }

    /// Writes the next block, one channel after the other. `false`: it is silent, and nothing was
    /// written to `target`.
    mutating func writeBlock(from position: Int64, to target: UnsafeMutablePointer<Float>) -> Bool {
        guard channels > 0 else { return false }
        let block = position..<position + Int64(Self.blockFrames)
        if fade < 1 || mirrored > 0 || !has(position, count: Self.blockFrames) {
            if fade == 0, !block.contains(where: { frameNumbers[Int($0 & Self.mask)] == $0 }) {
                for frame in block { store(frame, from: nil, 0) }
                return false
            }
            for frame in block { applyFade(to: frame) }
        }
        for channel in 0..<channels {
            let ring = samples + channel * Self.capacity
            let row = target + channel * Self.blockFrames
            for i in 0..<Self.blockFrames { row[i] = ring[Int((position + Int64(i)) & Self.mask)] }
        }
        return true
    }

    /// For a frame that is missing, or while the fade is not fully open. What sounds is in the ring
    /// afterwards.
    private mutating func applyFade(to frame: Int64) {
        if mirrored == 0, frameNumbers[Int(frame & Self.mask)] == frame {
            fade = min(1, fade + Self.fadeInStep)
            if fade < 1 { store(frame, from: frame, Self.curve(fade)) }
        } else if fade > 0 {
            if mirrored == 0 {
                // What is in the ring is already faded. So a fade-out always starts fully open.
                (fade, mirrored, mirrorStart) = (1, 1, frame)
            }
            fade = max(0, fade - Self.fadeOutStep)
            let source = mirrorStart - mirrored
            store(frame, from: source >= playsFrom ? source : nil, Self.curve(fade))
            mirrored = fade == 0 ? 0 : mirrored + 1
        } else {
            store(frame, from: nil, 0)
        }
    }

    private func store(_ frame: Int64, from source: Int64?, _ factor: Float) {
        let place = Int(frame & Self.mask)
        frameNumbers[place] = frame
        for channel in 0..<channels {
            let ring = samples + channel * Self.capacity
            ring[place] = source.map { ring[Int($0 & Self.mask)] * factor } ?? 0
        }
    }

    /// Goes on by one frame, and says how much of it is heard.
    private static func open(_ opening: inout Float) -> Float {
        guard opening < 1 else { return 1 }
        opening = min(1, opening + fadeInStep)
        return opening < 1 ? curve(opening) : 1
    }

    /// Soft at both ends.
    private static func curve(_ x: Float) -> Float { x * x * (3 - 2 * x) }

    // MARK: - Reading it off

    /// Who can be heard. `nil`: nobody, or it is still being checked.
    var talker: (ssrc: UInt32, payloadType: UInt8)? { isAccepted ? (ssrc, payloadType) : nil }

    func status(at now: Int64) -> StreamStatus {
        let isUnannounced = isAccepted && expected?.isUnannounced(payloadType) == true
        return StreamStatus(
            state: state(at: now), lost: lost, late: late, hasOwnTime: isAccepted && offset != 0,
            unannouncedPayloadType: isUnannounced ? payloadType : nil,
            drifts: drifts, bytesPerFrame: lastAnything.map { now - $0 < FrameTime.second } == true ? bytesPerFrame : nil)
    }

    private func state(at now: Int64) -> StreamState {
        guard let lastAnything else { return .searching }
        if now - lastAnything >= FrameTime.second { return .gone }
        if isAccepted {
            if now - lastArrival >= FrameTime.second { return .gone }
            return now - lastSound >= 2 * FrameTime.second ? .silent : .playing
        }
        if let refusal { return refusal }
        if unusable >= 100 { return .unreadable }
        // It is being checked.
        return hasPlayed ? .gone : .searching
    }

    /// The highest level since the last time someone asked.
    mutating func takePeak() -> Float {
        defer { peak = 0 }
        return peak
    }
}
