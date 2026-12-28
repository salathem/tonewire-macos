// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// SPEC section 3: a program that was halted goes on in another network. Its first packets would be faster
/// than whoever looks where it is, so the `SendPermit` has to stop them.
///
/// Nobody can halt himself and watch. So this runs the test program a second time, as another process that
/// only sends, and halts that one with `SIGSTOP`. Everything goes over the loopback interface with a reach of
/// zero.
///
/// Alone: `swift test --filter HaltTests`
@Suite struct HaltTests {
    /// What the second process needs to know: group, port, port for announcements, and a file with the last
    /// byte of the hardware address of the router. Only router 1 is allowed.
    private static let order = "TONEWIRE_HALT_TEST"
    /// The second process makes a file with this ending if it could have sent where nobody has allowed it.
    private static let wasOpen = ".open"
    private static var isSecond: Bool { ProcessInfo.processInfo.environment[order] != nil }

    @Test(.enabled(if: HaltTests.isSecond, "Only for the second process"), .timeLimit(.minutes(2)))
    func second() async throws {
        let order = try #require(ProcessInfo.processInfo.environment[Self.order])
            .split(separator: " ").map(String.init)
        let (port, announcements) = (try #require(UInt16(order[1])), try #require(UInt16(order[2])))
        let (network, clocks) = (PretendedNetwork(), LoopbackClocks([]))
        // The system takes long to answer. Otherwise the watch may be faster than the first packet by chance,
        // and this would pass without any `SendPermit`.
        network.change { ($0.routerFile, $0.hangsFor) = (order[3], 0.8) }
        let watch = network.watch(clocks.follower())
        let speaker = Speaker(announcementPort: announcements) { $0.permit = watch.permit }
        watch.start {}
        speaker.sender.begin(.test(order[0], port), from: TestSource(constant: 0.4))
        let parent = getppid()
        while getppid() == parent {
            if case .asking = watch.status, network.router == 1 { watch.answer(sends: true) }
            // The sender waits by itself after its first packet was refused. So its silence does not say
            // everything.
            if network.router == 2, watch.permit.ticket(for: .sound)?.isValid == true {
                try "".write(toFile: order[3] + Self.wasOpen, atomically: true, encoding: .utf8)
            }
            await pause(0.02)
        }
    }

    @Test("Halted, and then in another network: not a single packet", .enabled(if: !HaltTests.isSecond))
    func halted() async throws {
        let arguments = CommandLine.arguments
        // Another program that runs the tests, for example Xcode, would need other words.
        guard arguments[0].hasSuffix("swiftpm-testing-helper"),
              let place = arguments.firstIndex(of: "--test-bundle-path"), arguments.count > place + 1
        else { return print("This can only be tried with `swift test`") }
        let bundle = arguments[place + 1]
        let (group, port, announcements) = (Loopback.audioGroup(77), Loopback.freePort(), Loopback.freePort())
        let file = FileManager.default.temporaryDirectory.appending(path: "tonewire-\(UUID().uuidString)")
        try "1".write(to: file, atomically: true, encoding: .utf8)
        let here = Eavesdropper(group, port)
        let said = Eavesdropper(IPv4.text(SendTarget.announcementGroup), announcements)
        let other = Process()
        other.executableURL = URL(filePath: arguments[0])
        other.arguments = [
            "--test-bundle-path", bundle, "--filter", "HaltTests/second", bundle,
            "--testing-library", "swift-testing",
        ]
        other.environment = ProcessInfo.processInfo.environment.merging([
            Self.order: "\(group) \(port) \(announcements) \(file.path)",
        ]) { _, new in new }
        (other.standardOutput, other.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice)
        defer {
            other.terminate()
            here.stop(); said.stop()
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(atPath: file.path + Self.wasOpen)
        }
        try other.run()
        #expect(await until(20) { here.count > 300 && said.count > 0 })
        // So that the watch has looked more than once, and has already made longer what is allowed.
        await pause(3)
        #expect(kill(other.processIdentifier, SIGSTOP) == 0)
        await pause(0.3)
        (here.forget(), said.forget())
        try "2".write(to: file, atomically: true, encoding: .utf8)
        await pause(4)
        #expect(here.count == 0)
        #expect(kill(other.processIdentifier, SIGCONT) == 0)
        await pause(3)
        #expect(here.count == 0 && said.count == 0 && other.isRunning)
        #expect(!FileManager.default.fileExists(atPath: file.path + Self.wasOpen))
        // It has not simply given up: at home it sends again.
        try "1".write(to: file, atomically: true, encoding: .utf8)
        #expect(await until(20) { here.count > 300 })
    }
}
