// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Synchronization
import Testing
import TonewireAudio
import TonewireCore
import TonewireNet
import TonewireTestSupport
@testable import TonewireEngine

/// A `Worker` with a card and a network that do not exist, in artificial time. Half an hour passes in a
/// moment.
final class Bench {
    let card = PretendedCard()
    let desk = PretendedDesk()
    let network: PretendedNetwork
    private(set) var worker: Worker
    private let makeWorker: () -> Worker
    /// In steps of a quarter of a second, like the real engine.
    private static let step = FrameTime.second / 4
    private let time: Clock
    var setup: Setup?
    var incoming = Incoming()
    var asleep: Int64 = 0
    /// Somebody has just set it up. It ends when the card has the name.
    var mayRename: Bool {
        get { rename.value == 1 }
        set { rename.value = newValue ? 1 : 0 }
    }
    private let rename = Counter(0)
    private(set) var report = Report(light: .orange(.notSetUp))
    /// Every light that was different from the one before, with the second.
    private(set) var lights: [(time: Double, light: Light)] = []

    /// The network asks for the time from somewhere else.
    private final class Clock: Sendable {
        let now = Counter(1_000_000 * FrameTime.second)
    }

    init(_ setup: Setup? = .test(), hasClock: Bool = true) {
        let time = Clock()
        let network = PretendedNetwork { time.now.value }
        (self.time, self.network, self.setup) = (time, network, setup)
        if let setup {
            card.change { $0.driver = CardState.Driver(name: setup.name, channels: setup.channels) }
        }
        network.change { $0.clock = hasClock ? PretendedNetwork.clock : nil }
        let (list, desk) = (List(), desk)
        // The sound itself has tests of its own. Here it goes through as soon as the card is open.
        let parts = Worker.Parts(
            card: card, openOutlet: { network.open($0) { desk.maySend } },
            openInlet: network.listen, openSearch: network.search,
            flows: { [card] _, _ in card.isOpen }, neededDriver: 1, desk: desk)
        makeWorker = { [rename] in
            Worker(
                parts,
                Worker.Listeners(
                    announced: { list.all.append($0) }, named: { _ in rename.value = 0 },
                    followed: { list.followed.append(($0, $1)) }))
        }
        worker = makeWorker()
        self.list = list
        card.watch { [news] in news.value = 1 }
    }

    private final class List {
        var all: [UInt64] = []
        var followed: [(old: IncomingStream, new: IncomingStream)] = []
    }
    private let list: List
    private let news = Counter(0)
    var versions: [UInt64] { list.all }
    /// Which streams were found again elsewhere, or have another name.
    var followed: [(old: IncomingStream, new: IncomingStream)] { list.followed }
    var now: Int64 { time.now.value }
    private let beginning: Int64 = 1_000_000 * FrameTime.second
    /// In seconds.
    var seconds: Double { Double(now - beginning) / 1e9 }

    /// The network waits, the card gives blocks, and the worker does its steps.
    func run(_ seconds: Double, _ each: () -> Void = {}) {
        let end = now + Int64(seconds * 1e9)
        while now < end {
            time.now.value += Self.step
            card.giveNothing()
            look()
            each()
        }
    }

    func restartEngine() {
        worker.stop()
        worker = makeWorker()
    }

    func look() {
        let hasNews = news.value == 1
        news.value = 0
        report = worker.step(
            at: now, asleep: asleep, Worker.Wish(setup: setup, incoming: incoming, mayRename: mayRename),
            hasNews: hasNews)
        // Like the engine, which stores it.
        for one in list.followed { incoming.replace(one.old, with: one.new) }
        if report.light != lights.last?.light { lights.append((seconds, report.light)) }
    }

    /// `nil`: it took longer than so many seconds.
    func until(_ limit: Double = 60, _ isTrue: () -> Bool) -> Double? {
        let begin = now
        while !isTrue() {
            if Double(now - begin) / 1e9 > limit { return nil }
            run(0.25)
        }
        return Double(now - begin) / 1e9
    }

    var light: Light { report.light }
    var reason: Reason? { if case .orange(let reason) = light { reason } else { nil } }
}

/// A number that several threads may use.
final class Counter: Sendable {
    private let number: Mutex<Int64>
    init(_ value: Int64) { number = Mutex(value) }
    var value: Int64 {
        get { number.withLock(\.self) }
        set { number.withLock { $0 = newValue } }
    }
}
