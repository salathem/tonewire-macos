// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Synchronization
import Testing
import TonewireTestSupport
@testable import TonewireCore
@testable import TonewireNet

/// A finder, what it reports, and a post that reaches it. Never on the real address of the announcements: a
/// program that runs next to the tests would hear them too.
struct Search {
    let group = Loopback.group(200)
    let port = Loopback.freePort()
    let pretence = Pretence()
    let finder: StreamFinder
    private let target: LoopbackPost.Target
    private let reports = Reports()

    private final class Reports: Sendable { let all = Mutex<[StreamFinder.Report]>([]) }

    init(open: @escaping Reception.Open = Reception.openSocket) {
        target = LoopbackPost().target(group, port)
        finder = StreamFinder(StreamFinder.Source(
            interface: Loopback.interface, group: address(group), port: port, look: pretence.look, open: open,
            now: { [pretence] in pretence.now }))
    }

    func start() { finder.start { [reports] report in reports.all.withLock { $0.append(report) } } }

    func send(_ bytes: [UInt8]) { target.send(bytes) }
    /// Copied while it is locked. Otherwise the thread sanitizer takes the shared memory of the array for a
    /// mistake.
    var all: [StreamFinder.Report] { reports.all.withLock { $0.map(\.self) } }
    private var last: StreamFinder.Report { reports.all.withLock { $0.last } ?? StreamFinder.Report() }
    var streams: [AnnouncementList.Entry] { last.streams }
    var problem: NetworkProblem? { last.problem }
    var names: [String] { streams.map(\.stream.name) }

    /// Sends it again and again until it is true. The first ones may come before it listens.
    func send(_ bytes: [UInt8], until isTrue: () -> Bool) async -> Bool {
        await until {
            send(bytes)
            return isTrue()
        }
    }
}

extension LoopbackTests {
    /// SPEC section 4: finding streams.
    @Suite struct FinderTests {
        private static let announcement = Sample.sap(Sample.sdp)
        private static let found = AnnouncementList.Entry(
            stream: Sample.stream, source: address("192.0.2.1"), seenRecently: true,
            identity: Announcement.Identity(session: 1, origin: "192.0.2.1"))

        @Test("Section 4: hears announcements, and leaves the group when it is done") func hears() async {
            let search = Search()
            #expect(Loopback.memberships(search.group) == [])
            search.start()
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] })
            // The same once more is no news.
            for _ in 0..<5 { search.send(Self.announcement) }
            search.send([1, 2, 3])
            search.send([])
            // By the time this one is here, those before it have been read too.
            search.send(Sample.sap(Sample.sdp, first: 0x24))
            #expect(await until { search.streams == [] })
            #expect(search.all.count == 2 && search.problem == nil)
            #expect(Loopback.memberships(search.group) == [Loopback.interface])
            search.finder.stop()
            #expect(await until { Loopback.memberships(search.group) == [] })
            search.send(Self.announcement)
            await pause(0.3)
            #expect(search.all.count == 2)
        }

        @Test("Section 4: the usual address, and no other") func listensAtTheUsualAddress() {
            let source = StreamFinder.Source(interface: Loopback.interface)
            #expect(IPv4.text(source.group) == "239.255.255.255" && source.port == 9875)
        }

        @Test("Section 4, case 1: all five kinds of the payload type field") func payloadTypeField() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            let kinds = ["application/sdp\0", "application/sdp\r\n", "application/sdp\n", "application/sdp", ""]
            #expect(await until {
                for (i, type) in kinds.enumerated() {
                    let sdp = Sample.sdp.with("Monitor mix", "Mix \(i)").with("239.69.10.1", "239.69.10.\(i + 1)")
                    search.send(Sample.sap(sdp, hash: UInt8(i), type: type))
                }
                return search.names == ["Mix 0", "Mix 1", "Mix 2", "Mix 3", "Mix 4"]
            })
        }

        @Test("Section 4, cases 2 and 3: placeholders, and two sources with the same hash")
        func placeholdersAndSources() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            let placeholder = Sample.sdp.with("239.69.10.1", "239.255.255.255")
            let other = Sample.sdp.with("239.69.10.1", "239.69.10.2").with("Monitor mix", "Other")
            #expect(await until {
                search.send(Sample.sap(placeholder, source: 3))
                search.send(Sample.sap(other, source: 2))
                search.send(Self.announcement)
                return search.names == ["Monitor mix", "Other"]
            })
            #expect(search.streams.map(\.source) == [address("192.0.2.1"), address("192.0.2.2")])
        }

        /// The clock is the only thing that is not real here.
        @Test("Section 4, case 4: repeated only every five minutes, it stays in the list")
        func rarelyRepeated() async {
            let search = Search()
            defer { search.finder.stop() }
            let quiet = AnnouncementList.Entry(
                stream: Sample.stream, source: Self.found.source, seenRecently: false,
                identity: Self.found.identity)
            search.start()
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] })
            for _ in 0..<3 {
                search.pretence.skip(61)
                #expect(await until { search.streams == [quiet] })
                search.pretence.skip(239)
                await pause(0.5)
                #expect(search.streams == [quiet])
                search.send(Self.announcement)
                #expect(await until { search.streams == [Self.found] })
            }
            #expect(search.all.allSatisfy { $0.streams.count == 1 })
            // It does not stay forever, though.
            search.pretence.skip(3700)
            #expect(await until { search.streams == [] })
        }

        @Test("Section 4, case 6: 3000 damaged announcements") func damaged() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] })
            var random = SeededRandom(7)
            for i in 0..<3000 {
                var bytes = Sample.sap(Sample.sdp, hash: 9, source: 66)
                for _ in 0..<Int.random(in: 1...6, using: &random) {
                    bytes[Int.random(in: 0..<bytes.count, using: &random)] = .random(in: 0...255, using: &random)
                }
                if i % 3 == 0 { bytes.removeLast(Int.random(in: 0...bytes.count, using: &random)) }
                // Longer than any packet it has room for.
                if i % 500 == 0 { bytes += [UInt8](repeating: 65, count: 9100 - bytes.count) }
                search.send(bytes)
                if i % 100 == 0 { await pause(0.005) }
            }
            // The valid one gets another name. By the time that shows, everything before it has been read.
            let renamed = Sample.sap(Sample.sdp.with("Monitor mix", "Other mix"))
            #expect(await search.send(renamed) { search.names.contains("Other mix") })
            #expect(search.all.dropFirst().allSatisfy { report in
                report.streams.count <= 256 && report.streams.contains { $0.stream.group == Sample.stream.group }
            })
        }

        /// If the network forgets that we are listening, nothing comes any more, and nobody tells us.
        @Test func joinsAgainWhenItStaysSilent() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            #expect(await until { search.finder.joins == 1 })
            // Each time it has a look. When the second one begins, it is done with the first.
            for _ in 0..<2 {
                let looks = search.pretence.lookCount
                search.pretence.skip(10)
                #expect(await until { search.pretence.lookCount > looks })
            }
            #expect(search.finder.joins == 1)
            search.pretence.skip(15)
            #expect(await until { search.finder.joins == 2 })
        }

        @Test("Section 5: cable and adapter gone and back") func cableAndAdapter() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] })
            #expect(search.finder.joins == 1)
            search.pretence.unplugCable()
            #expect(await until { search.problem == .noAddress })
            var joins = search.finder.joins
            search.pretence.plugIn()
            #expect(await until { search.problem == nil })
            // It does not wait for half a minute to join again.
            #expect(search.finder.joins == joins + 1)
            search.pretence.unplugAdapter()
            #expect(await until { search.problem == .noInterface })
            #expect(Loopback.memberships(search.group) == [])
            joins = search.finder.joins
            search.pretence.plugIn()
            #expect(await until { search.problem == nil })
            #expect(search.finder.joins == joins + 1)
            // Nothing has become of the list in the meantime.
            #expect(search.streams == [Self.found])
        }

        @Test("Section 3: the port is taken, and then free again") func portTaken() async {
            let search = Search()
            defer { search.finder.stop() }
            let holder = socket(AF_INET, SOCK_DGRAM, 0)
            var place = Loopback.socketAddress(address(search.group), search.port)
            let works = withUnsafePointer(to: &place) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(holder, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            #expect(works)
            search.start()
            #expect(await until { search.problem == .portTaken })
            close(holder)
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] && search.problem == nil })
        }

        @Test func aBrokenSocketIsReplaced() async {
            let opened = Atomic(0)
            let search = Search { group, port throws(GroupSocket.Failure) in
                if opened.add(1, ordering: .relaxed).newValue <= 2 {
                    return GroupSocket(wrapping: BrokenSocket.new(), group: group)
                }
                return try GroupSocket(group: group, port: port)
            }
            defer { search.finder.stop() }
            search.start()
            #expect(await until { search.problem == .system(ENOTSOCK) })
            #expect(await search.send(Self.announcement) { search.streams == [Self.found] && search.problem == nil })
            #expect(opened.load(ordering: .relaxed) == 3)
        }

        /// Only the one that was started last reports anything.
        @Test func startedTwice() async {
            let search = Search()
            defer { search.finder.stop() }
            search.start()
            #expect(await until { search.finder.joins == 1 })
            let second = Mutex<[StreamFinder.Report]>([])
            search.finder.start { report in second.withLock { $0.append(report) } }
            await pause(0.5)
            #expect(await search.send(Self.announcement) { second.withLock { $0.last?.streams == [Self.found] } })
            #expect(search.all.isEmpty)
        }
    }
}
