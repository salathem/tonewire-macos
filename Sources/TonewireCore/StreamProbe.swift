// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// Finds out what a talker really sends, instead of believing its announcement or a setting.
///
/// The number of channels follows from the length of the packets and from how far their timestamps are
/// apart. How fast the frames come shows in their times of arrival over one second. The stream stays
/// silent for that long, and at least for 100 packets (SPEC section 2).
struct StreamProbe {
    enum Finding: Equatable {
        case undecided
        case known(channels: Int, rate: Int)
        case unreadable
    }

    private static let rates = [
        8000, 16_000, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000,
    ]
    /// Length and timestamp must be right this many times in a row.
    private static let minimumMatches = 100
    /// After so many we know its length well enough to look into the packets.
    private static let minimumToRead = 8
    /// For this long after a later packet an earlier one can still arrive.
    private static let overtakenLimit = 20 * FrameTime.millisecond
    /// 10 ms at 192 kHz.
    private static let framesLimit = 1920
    /// If packets arrive in one burst and are this much more punctual than all before, a jam is over.
    private static let jamFrom = 5 * FrameTime.millisecond
    private static let burst = FrameTime.millisecond

    let ssrc: UInt32
    let payloadType: UInt8
    /// When something came from it last.
    private(set) var lastArrival: Int64
    /// How many frames a packet has. 0: not known yet.
    private(set) var frames = 0
    /// Frames between the start of the first packet and that of the last one.
    private(set) var distance: Int64 = 0
    /// The earliest time at which the first frame can have been recorded, reckoned from the most
    /// punctual packet.
    private(set) var start = Int64.max

    private let since: Int64
    private var measuringSince: Int64
    private var length: Int
    private var sequenceNumber: UInt16
    private var timestamp: UInt32
    private var matches = 0
    /// When a packet last came that was further than all before.
    private var lastProgress: Int64
    /// When the current burst began, and how punctual the most punctual packet before it was.
    private var burstStart: Int64
    private var startBeforeBurst = Int64.max
    /// Whether it is the expected format at all.
    private(set) var format: FormatCheck
    private let expected: SampleFormat

    /// `expected`: L24 or L16.
    init(_ packet: RTPPacket, _ arrival: Int64, expected: SampleFormat) {
        self.expected = expected
        format = FormatCheck(expected)
        ssrc = packet.ssrc
        payloadType = packet.payloadType
        length = packet.audio.count
        sequenceNumber = packet.sequenceNumber
        timestamp = packet.timestamp
        since = arrival
        lastArrival = arrival
        measuringSince = arrival
        lastProgress = arrival
        burstStart = arrival
    }

    /// Only with packets of this talker.
    mutating func take(_ packet: RTPPacket, _ raw: UnsafeRawBufferPointer, _ arrival: Int64) -> Finding {
        let previousArrival = lastArrival
        lastArrival = arrival
        let packets = Int(Int16(bitPattern: packet.sequenceNumber &- sequenceNumber))
        let step = Int(Int32(bitPattern: packet.timestamp &- timestamp))
        // Repeated or overtaken. But if it only goes backwards for a while, the furthest packet was
        // wrong, or the talker counts anew.
        guard packets > 0 || arrival - lastProgress > Self.overtakenLimit else { return .undecided }
        lastProgress = arrival
        sequenceNumber = packet.sequenceNumber
        timestamp = packet.timestamp
        if frames == 0, packets == 1, (1...Self.framesLimit).contains(step) { frames = step }
        // One that lies far in the future does not belong here, even if its sequence number and its
        // timestamp fit together.
        let isPossible = packets > 0
            && FrameTime.duration(ofFrames: Int64(step)) < arrival - previousArrival + FrameTime.second
        guard packet.audio.count == length, frames > 0, step == packets * frames, isPossible else {
            // Does not fit what came before: once more from the start. If that goes on for too long,
            // it is no audio we know.
            (length, measuringSince, frames, distance) = (packet.audio.count, arrival, 0, 0)
            (start, matches, startBeforeBurst) = (.max, 0, .max)
            format = FormatCheck(expected)
            return arrival - since >= 2 * FrameTime.second ? .unreadable : .undecided
        }
        matches += 1
        distance += Int64(step)
        let here = arrival - FrameTime.duration(ofFrames: distance + Int64(frames))
        if arrival - burstStart > Self.burst {
            burstStart = arrival
            startBeforeBurst = start
        } else if startBeforeBurst != .max, here < startBeforeBurst - Self.jamFrom {
            // What was stuck in the jam does not count for the rate. Once more from here.
            measuringSince = arrival
            distance = 0
            start = arrival - FrameTime.duration(ofFrames: Int64(frames))
            startBeforeBurst = start
            return .undecided
        }
        start = min(start, here)
        guard matches >= Self.minimumToRead else { return .undecided }
        let perChannel = format.bytesPerSample * frames
        guard length % perChannel == 0 else { return .unreadable }
        let channels = length / perChannel
        // L16 with six channels is just as long as L24 with four.
        guard format.take(raw, packet.audio, frames: frames, channels: channels) else { return .unreadable }
        guard matches >= Self.minimumMatches, !format.isInDoubt else { return .undecided }
        return rate(after: arrival - measuringSince).map { .known(channels: channels, rate: $0) } ?? .undecided
    }

    /// `nil`: too early to tell.
    private func rate(after elapsed: Int64) -> Int? {
        guard elapsed >= FrameTime.second else { return nil }
        let measured = Double(distance) * 1e9 / Double(elapsed)
        guard let rate = Self.rates.min(by: { abs(Double($0) - measured) < abs(Double($1) - measured) })
        else { return nil }
        // If a packet at the start or at the end was very late, it becomes more precise with time.
        let isSure = abs(measured / Double(rate) - 1) < 0.03
        guard isSure || elapsed >= 4 * FrameTime.second else { return nil }
        return isSure ? rate : Int(measured)
    }
}
