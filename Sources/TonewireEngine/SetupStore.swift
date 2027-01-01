// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation
import TonewireCore
import TonewireNet

/// Where the `Setup` and the `Incoming` streams are stored: files that a person can read.
public struct SetupStore: Sendable {
    public enum Stored<Content: Equatable & Sendable>: Equatable, Sendable {
        case nothing
        /// There is a file, but nothing can be done with it. Somebody has to begin anew.
        case unreadable
        case found(Content)
    }

    /// Something could not be written.
    public struct Failure: Error {}

    private static let setup = "setup"
    private static let received = "received"
    private static let networks = "networks"

    public let folder: URL
    private var version: URL { folder.appending(path: "announced") }
    private var newName: URL { folder.appending(path: "new-name") }

    public init(folder: URL) { self.folder = folder }

    /// In the library of this user.
    public static var usual: SetupStore {
        SetupStore(
            folder: .applicationSupportDirectory.appending(path: "Tonewire", directoryHint: .isDirectory))
    }

    public func load() -> Stored<Setup> { load(Self.setup) }
    public func save(_ setup: Setup) throws(Failure) { try save(setup, Self.setup) }

    func loadIncoming() -> Stored<Incoming> { load(Self.received) }
    func save(_ incoming: Incoming) throws(Failure) { try save(incoming, Self.received) }

    /// Where somebody has allowed what. If nobody can read it, nothing is allowed anywhere, and it asks
    /// again. `clocks`: what version 0.3.0 has remembered. It only counts as long as there is no file.
    public func loadNetworks(clocks: Set<String> = []) -> [KnownNetwork] {
        let stored: Stored<[StoredNetwork]> = load(Self.networks)
        return switch stored {
        case .found(let all): all.map(\.network)
        case .nothing: KnownNetwork.from030(clocks)
        case .unreadable: []
        }
    }

    public func save(_ networks: [KnownNetwork]) throws(Failure) {
        try save(networks.map(StoredNetwork.init), Self.networks)
    }

    /// The same as a `KnownNetwork`, but with a date that a person can read.
    private struct StoredNetwork: Codable, Equatable, Sendable {
        var id: String
        var range: String
        var router: Bool
        /// `nil`: not since version 0.3.0.
        var lastSeen: String?
        /// `nil`: nobody has answered.
        var sends: Bool?
        var givesClock: Bool

        init(_ network: KnownNetwork) {
            (id, range, router) = (network.id, network.range, network.hasRouter)
            (sends, givesClock) = (network.sends, network.givesClock)
            lastSeen = network.lastSeen > 0
                ? Date(timeIntervalSince1970: Double(network.lastSeen)).formatted(.iso8601) : nil
        }

        var network: KnownNetwork {
            let date = lastSeen.flatMap { try? Date($0, strategy: .iso8601) }
            return KnownNetwork(
                id: id, hasRouter: router, range: range, lastSeen: Int64(date?.timeIntervalSince1970 ?? 0),
                sends: sends, givesClock: givesClock)
        }
    }

    private func load<Content: Decodable>(_ name: String) -> Stored<Content> {
        do {
            let data = try Data(contentsOf: folder.appending(path: "\(name).json"))
            return .found(try JSONDecoder().decode(Content.self, from: data))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .nothing
        } catch { return .unreadable }
    }

    /// Whatever was there before, readable or not, stays beside it as a copy.
    private func save(_ content: some Encodable, _ name: String) throws(Failure) {
        let file = folder.appending(path: "\(name).json")
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let new = try encoder.encode(content)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let old = try? Data(contentsOf: file) {
                if old == new { return }
                try old.write(to: folder.appending(path: "\(name).previous.json"), options: .atomic)
            }
            // Either all of it or nothing, even if the power fails right now.
            try new.write(to: file, options: .atomic)
        } catch { throw Failure() }
    }

    /// Where this program was when it ended, for the next one, see `LeftPlace`.
    private var left: URL { folder.appending(path: "left.json") }

    public func leave(_ place: LeftPlace?) {
        // An old one must not stay.
        try? FileManager.default.removeItem(at: left)
        guard let place, let data = try? JSONEncoder().encode(place) else { return }
        try? data.write(to: left, options: .atomic)
    }

    /// It only counts once.
    public func takeLeft() -> LeftPlace? {
        defer { try? FileManager.default.removeItem(at: left) }
        return (try? Data(contentsOf: left)).flatMap { try? JSONDecoder().decode(LeftPlace.self, from: $0) }
    }

    /// Somebody has given a name, but the card does not have it yet. Perhaps the card is only installed
    /// later.
    var hasNewName: Bool {
        get { FileManager.default.fileExists(atPath: newName.path(percentEncoded: false)) }
        nonmutating set {
            if newValue {
                try? Data().write(to: newName)
            } else {
                try? FileManager.default.removeItem(at: newName)
            }
        }
    }

    /// The highest version that was ever announced, see `OwnStream`. In a file of its own, so that a mere
    /// restart never touches the setup. If it is lost, it nearly always works without.
    var lastVersion: UInt64 {
        get {
            (try? String(contentsOf: version, encoding: .utf8)).flatMap {
                UInt64($0.trimming { $0.isWhitespace })
            } ?? 0
        }
        nonmutating set { try? Data("\(newValue)\n".utf8).write(to: version, options: .atomic) }
    }
}

extension String {
    func trimming(_ isUnwanted: (Character) -> Bool) -> String {
        guard let first = firstIndex(where: { !isUnwanted($0) }),
            let last = lastIndex(where: { !isUnwanted($0) })
        else { return "" }
        return String(self[first...last])
    }
}
