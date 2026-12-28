// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import CoreWLAN
import Darwin
import Foundation
import SystemConfiguration
import Testing
import TonewireCore
@testable import TonewireNet

/// What can be checked without any packet.
@Suite struct PartsTests {
    private static let tests = URL(filePath: #filePath).deletingLastPathComponent()

    /// All Swift files of a folder without their comments, by name.
    private func code(in folder: URL) throws -> [String: String] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return Dictionary(uniqueKeysWithValues: try files.filter { $0.pathExtension == "swift" }.map { file in
            let code = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                .map { $0.prefix(upTo: $0.firstRange(of: "//")?.lowerBound ?? $0.endIndex) }.joined(separator: "\n")
            return (file.deletingPathExtension().lastPathComponent, code)
        })
    }

    /// Each of these can send exactly one thing: sound and its announcements, and a network clock. Finding,
    /// receiving and following have nothing to do with it. This looks into the source, because a test can
    /// only see what happens.
    @Test func onlyTheseFilesCanSend() throws {
        let senders: Set = ["SendSocket", "NetworkClockLeader"]
        let sending = /\b(send\w*|write\w*|pwrite\w*|connect\w*|aio_write|NW\w+|CFSocket\w*|URLSession)\s*[(.]/
        let options = /\bIP_MULTICAST_(IF|TTL|LOOP)\b|\bSO_BROADCAST\b/
        let sources = try code(in: Self.tests.appending(path: "../../Sources/TonewireNet").standardizedFileURL)
        #expect(sources.count >= 15)
        // Whoever only follows the clock of a network least of all: it could become its leader.
        #expect(sources["NetworkClock"] != nil && sources["ClockBoard"] != nil)
        for (name, code) in sources {
            #expect((code.firstMatch(of: sending) != nil) == senders.contains(name), "\(name)")
            #expect((code.firstMatch(of: options) != nil) == senders.contains(name), "\(name)")
            for line in code.split(separator: "\n") where line.contains("import ") {
                let module = line.split(separator: " ").last.map(String.init) ?? ""
                let mayAskTheSystem = module == "SystemConfiguration"
                    && ["SendPlace", "SystemNetwork"].contains(name)
                #expect(["Darwin", "Synchronization", "TonewireCore"].contains(module) || mayAskTheSystem, "\(name)")
            }
        }
        func users(of word: String) -> Set<String> {
            Set(sources.filter { $0.value.contains(word) }.keys)
        }
        #expect(users(of: "SendSocket") == ["SendSocket", "OutgoingStream", "Transmission"])
        #expect(users(of: "transmit(") == ["SendSocket", "OutgoingStream", "Transmission"])
        #expect(users(of: "OutgoingStream") == ["OutgoingStream", "Transmission"])
        #expect(users(of: "Transmission") == ["Transmission", "StreamSender"])
        #expect(users(of: "StreamSender") == ["StreamSender", "Transmission"])
        // Nobody else can write the messages of a clock, or start a leader by accident.
        #expect(users(of: "PTPWriter") == ["NetworkClockLeader"])
        #expect(users(of: "NetworkClockLeader") == ["NetworkClockLeader"])
        // Exactly one call, and right before it the question whether that is allowed.
        let socket = try #require(sources["SendSocket"])
        #expect(socket.matches(of: sending).count == 1 && socket.matches(of: /isAllowed/).count == 1)
    }

    /// Tests get a sender only where it is certain that everything stays in this computer.
    @Test func testsSendOnlyOverTheLoopback() throws {
        let sender = /\b(StreamSender|SendSocket|Transmission)\(|\bopenSocket\(/
        let leader = /\bNetworkClockLeader(\.init)?\(/
        let targets = ["TonewireNetTests", "TonewireAudioTests", "TonewireCoreTests", "TonewireTestSupport"]
        for target in targets {
            let sources = try code(in: Self.tests.appending(path: "../\(target)").standardizedFileURL)
            #expect(sources.count >= 4)
            for (name, code) in sources {
                let (sends, leads) = (code.firstMatch(of: sender) != nil, code.firstMatch(of: leader) != nil)
                #expect(sends == (name == "LoopbackSender"), "\(target): \(name)")
                #expect(leads == (name == "LoopbackLeader"), "\(target): \(name)")
            }
        }
    }

    /// The hardware address that an interface uses at the moment, as `ifconfig` shows it. The one it was made
    /// with may be another one, but no packet carries that.
    private func usedAddress(of name: String) throws -> String? {
        let (tool, output) = (Process(), Pipe())
        tool.executableURL = URL(filePath: "/sbin/ifconfig")
        tool.arguments = [name]
        tool.standardOutput = output
        try tool.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        tool.waitUntilExit()
        return text.firstMatch(of: /ether ([0-9a-f:]+)/).map {
            $0.1.uppercased().replacingOccurrences(of: ":", with: "-")
        }
    }

    @Test("Section 3: what the system says about its interfaces") func interfaces() throws {
        #expect(SendPlace.now("en99") == nil && !SendPlace.isWiFi("en99") && !SendPlace.isWiFi(""))
        #expect(SendPlace.now("lo0") == SendPlace(
            interface: if_nametoindex("lo0"), address: INADDR_LOOPBACK, hardwareAddress: nil))
        // Another part of the system knows it too.
        let wiFi = Set(CWWiFiClient.shared().interfaceNames() ?? [])
        var known = 0
        for one in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
            guard let name = SCNetworkInterfaceGetBSDName(one) as String? else { continue }
            known += 1
            #expect(SendPlace.isWiFi(name) == wiFi.contains(name), "\(name)")
            // Without showing the addresses: they belong to somebody's computer.
            let isRight = try SendPlace.hardwareAddress(of: name).map(\.text) == usedAddress(of: name)
            #expect(isRight, "\(name)")
        }
        #expect(!SendPlace.isWiFi("lo0"))
        print("Interfaces: \(known), of which Wi-Fi \(wiFi.count)")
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
