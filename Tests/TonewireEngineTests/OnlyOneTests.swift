// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import Synchronization
import Testing
import TonewireNet
@testable import TonewireEngine

@Suite struct OnlyOneTests {
    /// Another program would do exactly the same. The lock belongs to the open file, not to the process.
    private func new(_ folder: TestFolder, _ name: String) -> OnlyOne {
        OnlyOne(folder: folder.url, name: name)
    }
    private let name = "org.tonewire.test.\(UUID().uuidString)"

    /// Like an app that runs: it shows its window, or stops and lets go.
    private func run(_ one: OnlyOne, hasWindow: Bool = false, takes seconds: Double = 0) -> (
        shown: Counter, ended: Counter
    ) {
        let (shown, ended) = (Counter(0), Counter(0))
        one.listen(show: { shown.value += 1 }, handOver: {
            usleep(UInt32(seconds * 1e6))
            ended.value += 1
            one.release(hasWindow: hasWindow)
        })
        return (shown, ended)
    }

    private func until(_ isTrue: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if isTrue() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test("Somebody opens the app while it runs: the one that runs shows its window, and the new one leaves")
    func openedTwice() async {
        let folder = TestFolder()
        let (first, second) = (new(folder, name), new(folder, name))
        #expect(first.claim(.byHand) == .goOn(hadWindow: false))
        let (shown, ended) = run(first)
        #expect(second.claim(.byHand) == .leave && second.claim(.byHand) == .leave)
        #expect(await until { shown.value >= 1 } && ended.value == 0)
        // When the first one has ended, the next one may.
        first.release(hasWindow: false)
        #expect(second.claim(.byHand) == .goOn(hadWindow: false))
    }

    @Test(
        "macOS starts one: it takes over, and never before the first one has let go",
        arguments: [true, false])
    func takesOver(_ hasWindow: Bool) async {
        let folder = TestFolder()
        let (first, second) = (new(folder, name), new(folder, name))
        #expect(first.claim(.byHand) == .goOn(hadWindow: false))
        let (shown, ended) = run(first, hasWindow: hasWindow, takes: 0.3)
        #expect(second.claim(.byLaunchd) == .goOn(hadWindow: hasWindow))
        #expect(ended.value == 1 && shown.value == 0)
        // Now the second one is the one, also for whoever comes by hand.
        let seen = run(second)
        #expect(new(folder, name).claim(.byHand) == .leave)
        #expect(await until { seen.shown.value == 1 })
        // The one before no longer listens, and its window is no longer worth anything.
        #expect(new(folder, name).claim(.byLaunchd) == .goOn(hadWindow: false) && ended.value == 1)
    }

    @Test("The first one hangs. After a while it is ended, and only once")
    func hangs() {
        let folder = TestFolder()
        let (first, second) = (new(folder, name), new(folder, name))
        #expect(first.claim(.byHand) == .goOn(hadWindow: false))
        var ended: [pid_t] = []
        let answer = second.claim(.byLaunchd, patience: 0.3) { process in
            ended.append(process)
            // The system lets go of the lock of a program that has ended.
            first.release(hasWindow: false)
        }
        #expect(answer == .goOn(hadWindow: false) && ended == [getpid()])
    }

    @Test("Whoever comes afterwards waits, without telling anybody to end")
    func afterwards() async {
        let folder = TestFolder()
        let (first, second) = (new(folder, name), new(folder, name))
        #expect(first.claim(.byLaunchd) == .goOn(hadWindow: false))
        let (shown, ended) = run(first)
        #expect(
            second.claim(.afterwards, patience: 0.2) { _ in Issue.record("It must not end anybody") }
                == .leave)
        #expect(shown.value == 0 && ended.value == 0)
        let end = Task.detached {
            try? await Task.sleep(for: .milliseconds(200))
            first.release(hasWindow: true)
        }
        #expect(second.claim(.afterwards) == .goOn(hadWindow: true) && ended.value == 0)
        await end.value
    }

    @Test("Opened by hand although macOS watches over it: then macOS starts the one that goes on")
    func leavesToAnother() async {
        let folder = TestFolder()
        let (first, second) = (new(folder, name), new(folder, name))
        #expect(first.claim(.byHand) == .goOn(hadWindow: false))
        // Nobody comes, or macOS does not even try. Then it goes on itself.
        #expect(!first.leave(to: { false }) && new(folder, name).claim(.byHand, patience: 0) == .leave)
        #expect(!first.leave(to: { true }, patience: 0.3))
        #expect(new(folder, name).claim(.byHand, patience: 0) == .leave)
        let answer = Mutex<OnlyOne.Answer?>(nil)
        let hasLeft = first.leave(to: {
            Thread {
                usleep(200_000)
                answer.withLock { $0 = second.claim(.byLaunchd) }
            }.start()
            return true
        })
        #expect(hasLeft)
        #expect(await until { answer.withLock(\.self) == .goOn(hadWindow: true) })
    }

    @Test("Another program holds the lock, and is killed. The system lets go of it")
    func otherProcess() throws {
        let folder = TestFolder()
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        let other = Process()
        other.executableURL = URL(filePath: "/usr/bin/lockf")
        let ready = folder.url.appending(path: "ready")
        other.arguments = [
            "-k", folder.url.appending(path: "running").path(), "/bin/sh", "-c",
            "touch '\(ready.path())'; exec sleep 60",
        ]
        try other.run()
        defer { if other.isRunning { other.terminate() } }
        for _ in 0..<400 where !FileManager.default.fileExists(atPath: ready.path()) { usleep(5000) }
        let one = new(folder, name)
        #expect(one.claim(.byHand) == .leave)
        other.terminate()
        other.waitUntilExit()
        #expect(one.claim(.afterwards, patience: 3) == .goOn(hadWindow: false))
    }
}
