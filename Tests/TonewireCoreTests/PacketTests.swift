// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Testing
import TonewireTestSupport
@testable import TonewireCore

/// The header of a packet and the log of sequence numbers.
@Suite struct PacketTests {
    private let edge = EdgeMemory()
    private func read(_ bytes: [UInt8]) -> RTPPacket? { edge.with(bytes) { RTPPacket($0) } }
    private let header: [UInt8] = [0x80, 99, 0x12, 0x34, 1, 2, 3, 4, 0xAA, 0xBB, 0xCC, 0xDD]
    /// The header with another first byte.
    private func header(_ first: UInt8) -> [UInt8] { [first] + header.dropFirst() }

    @Test func readsTheHeader() throws {
        let p = try #require(read(header + [1, 2, 3]))
        #expect(p == RTPPacket(header + [1, 2, 3]))
        #expect(p.payloadType == 99 && p.sequenceNumber == 0x1234)
        #expect(p.timestamp == 0x0102_0304 && p.ssrc == 0xAABB_CCDD && p.audio == 12..<15)
        // The marker (highest bit) is not part of the payload type.
        var marked = header
        marked[1] |= 0x80
        #expect(read(marked + [0])?.payloadType == 99)
    }

    @Test func skipsWhatIsNotAudio() {
        // Two further sources, an extension of one word, three bytes of padding at the end.
        let start = header(0x80 | 0x20 | 0x10 | 2)
        let bytes = start + Array(repeating: 7, count: 8) + [0, 0, 0, 1, 9, 9, 9, 9]
            + [1, 2, 3, 4, 5, 6] + [0, 0, 3]
        #expect(read(bytes)?.audio == 28..<34)
    }

    @Test func rejectsEverythingElse() {
        #expect(read([]) == nil)
        #expect(read(header) == nil)
        #expect(read(Array(header.prefix(11))) == nil)
        for first in [0x00, 0x40, 0xC0] as [UInt8] { #expect(read(header(first) + [1, 2, 3]) == nil) }
        for type in [0, 11, 95] as [UInt8] {
            #expect(read([0x80, type] + header.dropFirst(2) + [1, 2, 3]) == nil)
        }
        // More padding than there is, none at all, or nothing but padding.
        #expect(read(header(0xA0) + [1, 2, 200]) == nil)
        #expect(read(header(0xA0) + [1, 2, 0]) == nil)
        #expect(read(header(0xA0) + [1, 2, 3]) == nil)
        // The extension reaches beyond the end.
        #expect(read(header(0x90) + [0, 0, 0xFF, 0xFF, 1, 2, 3]) == nil)
        #expect(read(header(0x90) + [0, 0]) == nil)
        // So do the further sources.
        #expect(read(header(0x8F) + Array(repeating: 1, count: 60)) == nil)
    }

    @Test func keepsTrackOfSequenceNumbers() {
        var log = SequenceLog()
        log.start(at: 65_534)
        #expect(log.take(65_535) == .new && log.take(0) == .new && log.missing == 0)
        // 1 and 2 are missing, 2 arrives late, then once more.
        #expect(log.take(3) == .new && log.missing == 2)
        #expect(log.take(2) == .late && log.take(2) == .stale && log.take(3) == .stale)
        #expect(log.missing == 1)
        // Older than the start.
        #expect(log.take(65_000) == .stale && log.missing == 1)
        #expect(log.take(1) == .late && log.missing == 0)
        // Over several rounds: a number that was here once never looks like a repeat later.
        for i in 4..<200_000 where log.take(UInt16(truncatingIfNeeded: i)) != .new {
            Issue.record("\(i)")
        }
        #expect(log.missing == 0)
        #expect(log.take(UInt16(truncatingIfNeeded: 200_000 + 5000)) == .new && log.missing == 5000)
        // The skipped ones are not mistaken for those of an earlier round when they arrive late.
        #expect(log.take(UInt16(truncatingIfNeeded: 200_000 + 4990)) == .late && log.missing == 4999)
    }

    @Test func remembersTheSmallestOfTheLastTwoSeconds() {
        var minimum = SlidingMinimum()
        #expect(minimum.value == nil)
        minimum.take(5, at: 1_000_000_000)
        minimum.take(9, at: 2_000_000_000)
        #expect(minimum.value == 5)
        minimum.take(9, at: 2_700_000_000)
        #expect(minimum.value == 5)
        minimum.take(9, at: 3_100_000_000)
        #expect(minimum.value == 9)
        minimum.take(20, at: 90_000_000_000)
        #expect(minimum.value == 20)
    }

    @Test func convertsBetweenFramesAndTime() {
        #expect(FrameTime.duration(ofFrames: 48) == FrameTime.millisecond)
        #expect(FrameTime.duration(ofFrames: Int64(FrameTime.rate)) == FrameTime.second)
        for frames in [-48_001, -1, 0, 1, 47, 48_001] as [Int64] {
            #expect(FrameTime.frames(in: FrameTime.duration(ofFrames: frames)) == frames)
        }
    }
}

private extension RTPPacket {
    init?(_ bytes: [UInt8]) {
        guard let p = bytes.withUnsafeBytes({ RTPPacket($0) }) else { return nil }
        self = p
    }
}
