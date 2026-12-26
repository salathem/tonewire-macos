// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Testing
import TonewireCore
@testable import TonewireNet

/// What can be checked without any packet.
@Suite struct PartsTests {
    /// Finding and receiving never send anything, so there must not even be a call for it. This looks into the
    /// source, because a test can only see what happens.
    @Test func nothingIsEverSent() throws {
        let sending = /\b(send\w*|write\w*|pwrite\w*|connect\w*|aio_write|NW\w+|CFSocket\w*|URLSession)\s*[(.]/
        let options = /\bIP_MULTICAST_(IF|TTL|LOOP)\b|\bSO_BROADCAST\b/
        func code(_ file: URL) throws -> String {
            try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .map { $0.prefix(upTo: $0.firstRange(of: "//")?.lowerBound ?? $0.endIndex) }.joined(separator: "\n")
        }
        let tests = URL(filePath: #filePath).deletingLastPathComponent()
        let sources = tests.appending(path: "../../Sources/TonewireNet").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        #expect(files.count >= 10 && files.allSatisfy { $0.pathExtension == "swift" })
        for file in files {
            let code = try code(file)
            #expect(code.firstMatch(of: sending) == nil, "\(file.lastPathComponent)")
            #expect(code.firstMatch(of: options) == nil, "\(file.lastPathComponent)")
            for line in code.split(separator: "\n") where line.contains("import ") {
                let module = line.split(separator: " ").last.map(String.init) ?? ""
                #expect(["Darwin", "Synchronization", "TonewireCore"].contains(module), "\(file.lastPathComponent)")
            }
        }
        // It does find what the tests themselves send with.
        let post = try code(tests.appending(path: "Loopback.swift"))
        #expect(post.firstMatch(of: sending) != nil && post.firstMatch(of: options) != nil)
    }

    @Test func placeOnTheNetwork() {
        #expect(NetworkPlace.now("lo0") == NetworkPlace(interface: if_nametoindex("lo0"), address: INADDR_LOOPBACK))
        #expect(NetworkPlace.now("en99") == nil && NetworkPlace.now("") == nil)
    }

    @Test func hostClockThereAndBack() {
        let now = HostClock.now
        #expect(abs(HostClock.time(ofTicks: HostClock.ticks(at: now)) - now) < 100)
        #expect(HostClock.now >= now && HostClock.ticks(at: -5) == 0)
        let ticks = mach_absolute_time()
        #expect(abs(HostClock.time(ofTicks: ticks) - HostClock.now) < FrameTime.second)
    }

    @Test("Section 6: the delay that is shown") func delayMeter() {
        var meter = DelayMeter()
        let begin = 100 * FrameTime.second
        #expect(meter.value(at: begin) == nil)
        meter.take(3, at: begin)
        meter.take(9, at: begin + 1)
        meter.take(4, at: begin + 2)
        #expect(meter.value(at: begin + 2) == 9)
        // A single late one can be seen for one more second, and is then forgotten.
        meter.take(5, at: begin + FrameTime.second)
        #expect(meter.value(at: begin + FrameTime.second) == 9)
        meter.take(4, at: begin + 2 * FrameTime.second)
        #expect(meter.value(at: begin + 2 * FrameTime.second) == 5)
        // Nothing goes out any more.
        #expect(meter.value(at: begin + 3 * FrameTime.second) == 4)
        #expect(meter.value(at: begin + 4 * FrameTime.second) == nil)
        meter.take(6, at: begin + 9 * FrameTime.second)
        #expect(meter.value(at: begin + 9 * FrameTime.second) == 6)
    }
}
