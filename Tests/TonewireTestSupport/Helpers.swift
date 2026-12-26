// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import TonewireCore

/// Fixed random numbers, so that every run sees the same ones.
package struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    package init(_ seed: UInt64) { state = seed }
    package mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Puts the bytes right in front of forbidden memory: whoever reads even one byte too far crashes.
/// A normal array would hide such a mistake.
package final class EdgeMemory {
    private static let page = Int(getpagesize())
    private let space = mmap(nil, 3 * page, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)!

    package init() { precondition(mprotect(space + 2 * Self.page, Self.page, PROT_NONE) == 0) }
    deinit { munmap(space, 3 * Self.page) }

    package func with<T>(_ bytes: [UInt8], _ body: (UnsafeRawBufferPointer) -> T) -> T {
        let start = space + 2 * Self.page - bytes.count
        bytes.withUnsafeBytes {
            if let source = $0.baseAddress { start.copyMemory(from: source, byteCount: bytes.count) }
        }
        return body(UnsafeRawBufferPointer(start: start, count: bytes.count))
    }
}

package func address(_ text: String) -> UInt32 { IPv4.number(text)! }

package func readAnnouncement(_ bytes: [UInt8]) -> Announcement? {
    bytes.withUnsafeBytes { Announcement($0) }
}

/// Descriptions and announcements as a talker would write them.
package enum Sample {
    package static let sdp = """
        v=0
        o=- 1 0 IN IP4 192.0.2.1
        s=Monitor mix
        c=IN IP4 239.69.10.1/32
        t=0 0
        m=audio 5004 RTP/AVP 96
        i=Aux 1/2
        a=rtpmap:96 L24/48000/2
        a=ptime:1
        a=recvonly

        """.replacingOccurrences(of: "\n", with: "\r\n")

    /// The same with LF only. Taken out as bytes, because Swift treats CR LF as one character.
    package static let sdpWithLF = String(decoding: sdp.utf8.filter { $0 != 13 }, as: UTF8.self)

    /// What a listener should find in `sdp`.
    package static let stream = Announcement.Stream(
        name: "Monitor mix", group: "239.69.10.1", port: 5004, channels: 2, rate: 48_000, format: .l24,
        payloadType: 96)

    package static func sap(
        _ sdp: String, first: UInt8 = 0x20, hash: UInt8 = 1, source: UInt8 = 1, type: String = "application/sdp\0"
    ) -> [UInt8] {
        [first, 0, 0x67, hash, 192, 0, 2, source] + Array(type.utf8) + Array(sdp.utf8)
    }
}

extension String {
    package func with(_ old: String, _ new: String) -> String { replacingOccurrences(of: old, with: new) }
}
