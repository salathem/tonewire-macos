// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Foundation
import os
import Synchronization
import TonewireCore
import TonewireNet

/// Brings the sound of the card "Tonewire" into the network, from the moment it is set up, for ever.
///
/// There is no switch for sending. Whatever goes missing, be it the card, the cable, the address or the
/// clock, it tries again until it is back. `report` says at any time how it is.
///
/// It works on a thread of its own, because the audio system sometimes takes long to answer. A window never
/// has to wait for it.
public final class Engine: Sendable {
    private struct Shared {
        var setup: Setup?
        var report: Report
        /// When the step began that is still running. `nil`: none is.
        var began: Int64?
        var meter: LevelMeter?
        var outlet: (any StreamOutlet)?
        var isRunning = false
        /// The card should get the name of the setup, although that disturbs whoever is using it.
        var mayRename: Bool
    }

    /// If one step takes longer, the audio system hangs.
    private static let hangsAfter = 8 * FrameTime.second
    private static let pause = DispatchTimeInterval.milliseconds(250)
    /// So long it takes until all streams have said goodbye.
    private static let goodbye: UInt32 = 300_000
    private static let log = Logger(subsystem: "org.tonewire.mac", category: "engine")

    private let store: SetupStore
    private let parts: Worker.Parts
    private let shared: Mutex<Shared>
    private let hasNews = Atomic(false)
    private let isStopping = Atomic(false)
    private let alarm = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    /// There was a setup, but nobody can read it.
    public let hasLostSetup: Bool

    /// The real one. It opens no card and sends nothing until `start` is called, and until somebody has set
    /// it up.
    public convenience init(store: SetupStore = .usual) {
        self.init(store, Worker.Parts(card: TonewireCard(), openOutlet: { NetworkOutlet(interface: $0) }))
    }

    init(_ store: SetupStore, _ parts: Worker.Parts) {
        self.store = store
        self.parts = parts
        let stored = store.load()
        hasLostSetup = stored == .unreadable
        var setup: Setup?
        if case .setup(let it) = stored { setup = it }
        shared = Mutex(
            Shared(
                setup: setup,
                report: Report(light: .orange(setup == nil ? .notSetUp : .preparing), setup: setup),
                mayRename: store.hasNewName))
    }

    // MARK: - From any thread

    /// Only once. Until `stop` it stays alive, even if nobody holds on to it.
    public func start() {
        shared.withLock { $0.isRunning = true }
        let thread = Thread { self.run() }
        thread.name = "Tonewire engine"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Fades out, says goodbye and closes the card. Returns when that is done, after about a third of a
    /// second.
    public func stop() {
        guard shared.withLock({ content in
            defer { content.isRunning = false }
            return content.isRunning
        }) else { return }
        isStopping.store(true, ordering: .relaxed)
        alarm.signal()
        if finished.wait(timeout: .now() + 2) == .timedOut {
            // The audio system hangs. The others should know all the same that nothing more comes.
            shared.withLock(\.outlet)?.stop()
            usleep(Self.goodbye)
        }
    }

    public var setup: Setup? { shared.withLock(\.setup) }

    /// Stores it, and then uses it. With another name, the card goes away for half a second, and programs may
    /// have to choose it again. So tell the user before, and who is using it: `report.programs`.
    ///
    /// The sound pauses until it has listened at the address again, about 13 seconds. If it is the same as
    /// before, nothing happens at all.
    public func change(to setup: Setup) throws(SetupStore.Failure) {
        guard setup.problem == nil else { throw SetupStore.Failure() }
        try store.save(setup)
        let isNew = shared.withLock { content in
            content.setup = setup
            content.mayRename = content.report.cardName != setup.name
            return content.mayRename
        }
        store.hasNewName = isNew
        alarm.signal()
    }

    public var report: Report {
        shared.withLock { content in
            var report = content.report
            // Perhaps the engine does not know the newest setup yet.
            if report.setup != content.setup {
                report = Report(light: .orange(.preparing), setup: content.setup)
                report.hasCard = content.report.hasCard
                (report.cardName, report.programs) = (content.report.cardName, content.report.programs)
            }
            if let began = content.began, HostClock.now - began > Self.hangsAfter {
                report.light = .orange(.audioSystemHangs)
            }
            return report
        }
    }

    /// The highest level of every channel since somebody last asked. 1 is full level. Only one may ask.
    public func takeLevels() -> [Float] { shared.withLock(\.meter)?.takeAll() ?? [] }

    // MARK: - The thread

    private func run() {
        let worker = Worker(
            parts, lastVersion: store.lastVersion, remember: { [store] in store.lastVersion = $0 }
        ) { name in
            self.shared.withLock { content in
                // Perhaps somebody has already chosen another one.
                if content.setup?.name == name { content.mayRename = false }
            }
            self.store.hasNewName = self.shared.withLock(\.mayRename)
        }
        parts.card.watch { [weak self] in
            self?.hasNews.store(true, ordering: .relaxed)
            self?.alarm.signal()
        }
        var light: Light?
        while !isStopping.load(ordering: .relaxed) {
            let (setup, mayRename) = shared.withLock { content in
                content.began = HostClock.now
                return (content.setup, content.mayRename)
            }
            let hasNews = hasNews.exchange(false, ordering: .relaxed)
            let report = worker.step(
                at: HostClock.now, asleep: Self.asleep, setup: setup, mayRename: mayRename, hasNews: hasNews)
            shared.withLock { content in
                content.began = nil
                content.report = report
                content.meter = worker.job?.meter
                content.outlet = worker.job?.outlet
            }
            if report.light != light {
                light = report.light
                Self.log.notice("\(String(describing: report.light), privacy: .public)")
            }
            _ = alarm.wait(timeout: .now() + Self.pause)
            // Several messages at once are worth only one look.
            while alarm.wait(timeout: .now()) == .success {}
        }
        worker.stop()
        usleep(Self.goodbye)
        finished.signal()
    }

    /// The one clock goes on while the computer sleeps, the other one does not.
    private static var asleep: Int64 {
        HostClock.time(ofTicks: mach_continuous_time()) - HostClock.time(ofTicks: mach_absolute_time())
    }
}
